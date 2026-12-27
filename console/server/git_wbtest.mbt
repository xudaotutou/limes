///|
/// P1b HTTP tests: Projects CRUD/validation/audit, Git repository and Project session
/// creation, Git source listing/content refusal, patch export, push statuses/audit and
/// route/Allow/401/405/404 rules. Local bare-repository fixtures only (no network).

// --- git fixture + fake socket launcher helpers ---------------------------------------

///|
#cfg(not(platform="windows"))
#derive(Eq, Debug)
struct GsFixture {
  bare : String
  work : String
  url : String
  c1 : String
  c2 : String
}

///|
#cfg(not(platform="windows"))
fn gs_env() -> Map[String, String] {
  let env = @launcher.filtered_env()
  env.set("GIT_AUTHOR_NAME", "Test")
  env.set("GIT_AUTHOR_EMAIL", "test@example.com")
  env.set("GIT_COMMITTER_NAME", "Test")
  env.set("GIT_COMMITTER_EMAIL", "test@example.com")
  env
}

///|
#cfg(not(platform="windows"))
async fn gs_run(args : Array[String], cwd : String?) -> @launcher.CommandOutput {
  let full : Array[String] = []
  match cwd {
    Some(dir) => {
      full.push("-C")
      full.push(dir)
    }
    None => ()
  }
  for arg in args {
    full.push(arg)
  }
  match @launcher.run_program("git", full, gs_env(), None, Some(30000)) {
    Ok(output) => output
    Err(error) => abort("git spawn failed: " + error)
  }
}

///|
#cfg(not(platform="windows"))
async fn gs_must(
  args : Array[String],
  cwd : String?,
) -> @launcher.CommandOutput {
  let output = gs_run(args, cwd)
  if output.exit_code != 0 {
    abort("git failed (" + args.join(" ") + "): " + output.stderr)
  }
  output
}

///|
#cfg(not(platform="windows"))
async fn gs_stdout(args : Array[String], cwd : String?) -> String {
  gs_must(args, cwd).stdout.trim().to_owned()
}

///|
#cfg(not(platform="windows"))
async fn gs_fixture(home : String, name : String) -> GsFixture {
  let root = @core.join_path(home, "git-fixtures")
  @fs.mkdir(root, recursive=true, allow_existing=true) catch {
    error => abort("could not create fixture root: " + error.to_string())
  }
  let bare = @core.join_path(root, name + ".git")
  let work = @core.join_path(root, name + "-src")
  gs_must(["init", "--bare", "--initial-branch=main", bare], None) |> ignore
  gs_must(["init", "--initial-branch=main", work], None) |> ignore
  write_at(@core.join_path(work, "README.md"), "hello repo\n")
  gs_must(["add", "-A"], Some(work)) |> ignore
  gs_must(["commit", "-m", "seed one"], Some(work)) |> ignore
  let c1 = gs_stdout(["rev-parse", "HEAD"], Some(work))
  write_at(@core.join_path(work, "app.txt"), "two\n")
  gs_must(["add", "-A"], Some(work)) |> ignore
  gs_must(["commit", "-m", "seed two"], Some(work)) |> ignore
  let c2 = gs_stdout(["rev-parse", "HEAD"], Some(work))
  gs_must(["push", bare, "main:refs/heads/main"], Some(work)) |> ignore
  GsFixture::{ bare, work, url: "file://" + bare, c1, c2, }
}

///|
/// A fake Docker-compatible socket launcher that accepts image inspect, container create
/// and start so session create/push flows can run without Docker.
#cfg(not(platform="windows"))
fn gs_launcher(home : String, config : @core.Config) -> @launcher.Launcher {
  let settings = launcher_settings_from(config)
  let exchange = async fn(
    request : @launcher.SocketRequest,
  ) -> Result[@launcher.SocketResponse, String] {
    let _ = @async.sleep(0)
    if request.verb == "GET" && request.path.has_prefix("/images/") {
      return Ok(@launcher.SocketResponse::{ status: 200, body: "{}", })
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
    if request.verb == "GET" && request.path.contains("/containers/") {
      return Ok(@launcher.SocketResponse::{
        status: 404,
        body: "{\"message\":\"no such container\"}",
      })
    }
    Ok(@launcher.SocketResponse::{ status: 500, body: "unexpected", })
  }
  @launcher.Launcher::Socket(
    @launcher.SocketLauncher::with_exchange(
      settings,
      home,
      @core.join_path(home, "audit/usage.jsonl"),
      exchange,
    ),
  )
}

///|
fn gs_project_body(
  name : String,
  repo_url : String,
  ref : String?,
  instructions : String,
) -> String {
  let ref_part = match ref {
    Some(value) => ",\"ref\":" + @json.Json::string(value).stringify()
    None => ""
  }
  "{\"name\":" +
  @json.Json::string(name).stringify() +
  ",\"repo_url\":" +
  @json.Json::string(repo_url).stringify() +
  ref_part +
  ",\"instructions\":" +
  @json.Json::string(instructions).stringify() +
  "}"
}

///|
fn gs_field_is_null(fields : Map[String, @json.Json], key : String) -> Bool {
  match fields.get(key) {
    Some(@json.Json::Null) | None => true
    _ => false
  }
}

///|
fn gs_audit_count(
  rows : Array[@db.AuditRow],
  action : String,
  target : String,
  ok : Bool,
) -> Int32 {
  let mut count = 0
  for row in rows {
    if row.action == action && row.session == target && row.ok == ok {
      count += 1
    }
  }
  count
}

///|
#cfg(not(platform="windows"))
async fn gs_read_text(path : String) -> String {
  @fs.read_text(path) catch {
    _ => ""
  }
}

///|
#cfg(not(platform="windows"))
async fn gs_remote_branch(bare : String, branch : String) -> String? {
  let output = gs_run(
    ["rev-parse", "--verify", "refs/heads/" + branch],
    Some(bare),
  )
  if output.exit_code == 0 {
    Some(output.stdout.trim().to_owned())
  } else {
    None
  }
}

///|
#cfg(not(platform="windows"))
async fn gs_mark_done(home : String, session : String) -> Unit {
  write_at(
    @core.join_path(@core.join_path(home, "sessions"), session) + "/meta.json",
    "{\"session\":\"" +
    session +
    "\",\"status\":\"done\",\"task\":\"t\",\"started\":\"epoch:1\"}",
  )
}

// --- routes / Allow / auth / 405 / 404 ------------------------------------------------

///|
test "p1b routes: exact matching, Allow headers and catch-all 404" {
  let projects = match_route("/api/projects")
  assert_true(projects.kind is Projects)
  assert_eq(projects.allow, "GET,POST")
  assert_eq(route_allows(projects, @http.Get), true)
  assert_eq(route_allows(projects, @http.Post), true)
  assert_eq(route_allows(projects, @http.Put), false)
  assert_eq(route_allows(projects, @http.Head), false)
  let detail = match_route("/api/projects/prj_abc")
  assert_true(detail.kind is ProjectDetail)
  assert_eq(detail.raw_id, "prj_abc")
  assert_eq(detail.allow, "GET,PUT,DELETE")
  assert_eq(route_allows(detail, @http.Get), true)
  assert_eq(route_allows(detail, @http.Put), true)
  assert_eq(route_allows(detail, @http.Delete), true)
  assert_eq(route_allows(detail, @http.Post), false)
  for
    path in [
      "/api/projects/", "/api/projects/a/b", "/api/projects/prj_abc/extra",
    ] {
    assert_true(match_route(path).kind is Static, msg=path)
  }
  let patch = match_route("/api/sessions/demo/export/patch")
  assert_true(patch.kind is SessionExportPatch)
  assert_eq(patch.raw_id, "demo")
  assert_eq(patch.allow, "GET,HEAD")
  assert_eq(route_allows(patch, @http.Get), true)
  assert_eq(route_allows(patch, @http.Head), true)
  assert_eq(route_allows(patch, @http.Post), false)
  let push = match_route("/api/sessions/demo/push")
  assert_true(push.kind is SessionPush)
  assert_eq(push.raw_id, "demo")
  assert_eq(push.allow, "POST")
  assert_eq(route_allows(push, @http.Post), true)
  assert_eq(route_allows(push, @http.Get), false)
  for
    path in [
      "/api/sessions/demo/export/patch/", "/api/sessions/demo/export/patch/x", "/api/sessions/demo/push/",
      "/api/sessions/demo/push/x",
    ] {
    assert_true(match_route(path).kind is Static, msg=path)
  }
}

///|
async test "p1b routes: auth-before-404/405 and exact Allow/404 checks over HTTP" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-p1b-routes")
  let token = Some(TOKEN)
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    // Unauthenticated requests on the new routes are 401 before 404/405.
    for
      (verb, path) in [
        ("GET", "/api/projects"),
        ("POST", "/api/projects"),
        ("GET", "/api/projects/prj_x"),
        ("PUT", "/api/projects/prj_x"),
        ("DELETE", "/api/projects/prj_x"),
        ("GET", "/api/sessions/x/export/patch"),
        ("POST", "/api/sessions/x/push"),
        ("GET", "/api/projects/"),
        ("GET", "/api/sessions/x/push/"),
      ] {
      let unauth = request_ok(port, verb, path, None, None, None)
      assert_eq(unauth.status, 401, msg=verb + " " + path)
      assert_eq(header_of(unauth, "www-authenticate"), "Bearer", msg=path)
    }
    // Wrong methods get 405 with the exact Allow header.
    for
      (verb, path, allow) in [
        ("PUT", "/api/projects", "GET,POST"),
        ("HEAD", "/api/projects", "GET,POST"),
        ("POST", "/api/projects/prj_x", "GET,PUT,DELETE"),
        ("POST", "/api/sessions/x/export/patch", "GET,HEAD"),
        ("PUT", "/api/sessions/x/push", "POST"),
        ("GET", "/api/sessions/x/push", "POST"),
      ] {
      let wrong = request_ok(port, verb, path, token, None, None)
      assert_eq(wrong.status, 405, msg=verb + " " + path)
      assert_eq(header_of(wrong, "allow"), allow, msg=verb + " " + path)
    }
    // Trailing slash and extra segments stay catches (404 for GET with a token).
    for
      path in [
        "/api/projects/", "/api/projects/a/b", "/api/sessions/x/export/patch/", "/api/sessions/x/push/",
      ] {
      let missing = request_ok(port, "GET", path, token, None, None)
      assert_eq(missing.status, 404, msg=path)
    }
    // Unknown project is 404 with the documented message.
    let unknown = request_ok(
      port,
      "GET",
      "/api/projects/prj_missing",
      token,
      None,
      None,
    )
    assert_eq(unknown.status, 404, msg=unknown.body)
    assert_eq(files_error(unknown), "no project with id \"prj_missing\"")
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- projects CRUD ---------------------------------------------------------------------

///|
async test "projects: create, list, get, update, delete and audit rows" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-projects-crud")
  let token = Some(TOKEN)
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    // Create: whitespace-trimmed name, trimmed ref, instructions verbatim.
    let created = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      Some("application/json"),
      Some(
        gs_project_body(
          "  My Project  ",
          "https://example.com/org/repo.git",
          Some(" main "),
          "# Notes\nline two\n",
        ),
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    let project = as_object(
      as_object(parse_json(created.body)).get("project").unwrap(),
    )
    let id = field_string(project, "id")
    assert_true(id.has_prefix("prj_"))
    assert_eq(id.length(), 28)
    assert_eq(field_string(project, "name"), "My Project")
    assert_eq(
      field_string(project, "repo_url"),
      "https://example.com/org/repo.git",
    )
    assert_eq(field_string(project, "ref"), "main")
    assert_eq(field_string(project, "instructions"), "# Notes\nline two\n")
    let created_at = field_int(project, "created_at")
    let updated_at = field_int(project, "updated_at")
    assert_true(created_at > 0)
    assert_eq(updated_at, created_at)
    assert_true(files_audited(home, "project_create", id, true))

    // A second project with no ref/instructions: ref null, instructions "".
    let second = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      Some("application/json"),
      Some(gs_project_body("Second", "file:///tmp/second.git", None, "")),
    )
    assert_eq(second.status, 201, msg=second.body)
    let second_obj = as_object(
      as_object(parse_json(second.body)).get("project").unwrap(),
    )
    let second_id = field_string(second_obj, "id")
    assert_true(second_id != id)
    assert_eq(gs_field_is_null(second_obj, "ref"), true)
    assert_eq(field_string(second_obj, "instructions"), "")

    // List contains both projects (newest first; same-second order by id).
    let listed = request_ok(port, "GET", "/api/projects", token, None, None)
    assert_eq(listed.status, 200, msg=listed.body)
    let items = as_array(
      as_object(parse_json(listed.body)).get("projects").unwrap(),
    )
    assert_eq(items.length(), 2)
    let mut saw_first = false
    let mut saw_second = false
    for item in items {
      let obj = as_object(item)
      if field_string(obj, "id") == id {
        saw_first = true
      }
      if field_string(obj, "id") == second_id {
        saw_second = true
      }
    }
    assert_true(saw_first)
    assert_true(saw_second)
    let audit_after_list = files_audit_rows(home).length()
    assert_eq(audit_after_list, 2)

    // Get one.
    let got = request_ok(port, "GET", "/api/projects/" + id, token, None, None)
    assert_eq(got.status, 200, msg=got.body)
    assert_eq(
      field_string(
        as_object(as_object(parse_json(got.body)).get("project").unwrap()),
        "name",
      ),
      "My Project",
    )
    assert_eq(files_audit_rows(home).length(), audit_after_list)

    // Full replace: name/url/ref/instructions change; created_at is preserved.
    let updated = request_ok(
      port,
      "PUT",
      "/api/projects/" + id,
      token,
      Some("application/json"),
      Some(
        gs_project_body(
          "Renamed",
          "http://localhost:8080/repo",
          Some("dev"),
          "new notes",
        ),
      ),
    )
    assert_eq(updated.status, 200, msg=updated.body)
    let updated_obj = as_object(
      as_object(parse_json(updated.body)).get("project").unwrap(),
    )
    assert_eq(field_string(updated_obj, "name"), "Renamed")
    assert_eq(
      field_string(updated_obj, "repo_url"),
      "http://localhost:8080/repo",
    )
    assert_eq(field_string(updated_obj, "ref"), "dev")
    assert_eq(field_string(updated_obj, "instructions"), "new notes")
    assert_eq(field_int(updated_obj, "created_at"), created_at)
    assert_true(field_int(updated_obj, "updated_at") >= updated_at)
    assert_true(files_audited(home, "project_update", id, true))

    // Put with no ref clears it.
    let cleared = request_ok(
      port,
      "PUT",
      "/api/projects/" + id,
      token,
      Some("application/json"),
      Some(gs_project_body("Renamed", "http://localhost:8080/repo", None, "x")),
    )
    assert_eq(cleared.status, 200, msg=cleared.body)
    let cleared_obj = as_object(
      as_object(parse_json(cleared.body)).get("project").unwrap(),
    )
    assert_eq(gs_field_is_null(cleared_obj, "ref"), true)

    // Update/delete of a missing project: 404 and audited false.
    let missing_put = request_ok(
      port,
      "PUT",
      "/api/projects/prj_" + "0".repeat(24),
      token,
      Some("application/json"),
      Some(gs_project_body("Nope", "https://example.com/x.git", None, "")),
    )
    assert_eq(missing_put.status, 404, msg=missing_put.body)
    assert_true(
      files_audited(home, "project_update", "prj_" + "0".repeat(24), false),
    )
    let missing_delete = request_ok(
      port,
      "DELETE",
      "/api/projects/prj_" + "0".repeat(24),
      token,
      None,
      None,
    )
    assert_eq(missing_delete.status, 404, msg=missing_delete.body)
    assert_true(
      files_audited(home, "project_delete", "prj_" + "0".repeat(24), false),
    )

    // Delete: 204 with no body, audited true; the project is gone; a repeat is 404 false.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/projects/" + id,
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    assert_eq(deleted.body, "")
    assert_true(files_audited(home, "project_delete", id, true))
    let gone = request_ok(port, "GET", "/api/projects/" + id, token, None, None)
    assert_eq(gone.status, 404, msg=gone.body)
    let again = request_ok(
      port,
      "DELETE",
      "/api/projects/" + id,
      token,
      None,
      None,
    )
    assert_eq(again.status, 404, msg=again.body)
    assert_eq(
      gs_audit_count(files_audit_rows(home), "project_delete", id, false),
      1,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "projects: validation rejects bad names, URLs, refs, instructions and types without audit" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-projects-validation")
  let token = Some(TOKEN)
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let long_name = "n".repeat(101)
    let long_instructions = "i".repeat(16385)
    let bad_url = "ssh://git@github.com/org/repo.git"
    let bad = [
      ("missing name", "{\"repo_url\":\"https://example.com/x.git\"}"),
      (
        "blank name",
        gs_project_body("   ", "https://example.com/x.git", None, ""),
      ),
      (
        "long name",
        gs_project_body(long_name, "https://example.com/x.git", None, ""),
      ),
      (
        "control name", "{\"name\":\"a\\u0001b\",\"repo_url\":\"https://example.com/x.git\"}",
      ),
      ("missing url", "{\"name\":\"P\"}"),
      ("bad url", gs_project_body("P", bad_url, None, "")),
      (
        "url userinfo",
        gs_project_body("P", "https://u:p@example.com/x.git", None, ""),
      ),
      (
        "bad ref",
        gs_project_body("P", "https://example.com/x.git", Some("-bad"), ""),
      ),
      (
        "long instructions",
        gs_project_body(
          "P",
          "https://example.com/x.git",
          None,
          long_instructions,
        ),
      ),
      (
        "non-string name", "{\"name\":7,\"repo_url\":\"https://example.com/x.git\"}",
      ),
      (
        "non-string ref", "{\"name\":\"P\",\"repo_url\":\"https://example.com/x.git\",\"ref\":7}",
      ),
      (
        "non-string instructions", "{\"name\":\"P\",\"repo_url\":\"https://example.com/x.git\",\"instructions\":7}",
      ),
    ]
    for (label, body) in bad {
      let response = request_ok(
        port,
        "POST",
        "/api/projects",
        token,
        Some("application/json"),
        Some(body),
      )
      assert_eq(response.status, 400, msg=label + ": " + response.body)
    }
    // Wrong content type and malformed JSON are 400 too.
    let no_ct = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      None,
      Some("{\"name\":\"P\",\"repo_url\":\"https://example.com/x.git\"}"),
    )
    assert_eq(no_ct.status, 400, msg=no_ct.body)
    let bad_json = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      Some("application/json"),
      Some("not json"),
    )
    assert_eq(bad_json.status, 400, msg=bad_json.body)
    // Nothing was created and no project audit row was written.
    let listed = request_ok(port, "GET", "/api/projects", token, None, None)
    assert_eq(
      as_array(as_object(parse_json(listed.body)).get("projects").unwrap()).length(),
      0,
    )
    let audit = files_audit_rows(home)
    for action in ["project_create", "project_update", "project_delete"] {
      let mut count = 0
      for row in audit {
        if row.action == action {
          count += 1
        }
      }
      assert_eq(count, 0, msg="no " + action + " audit on validation failures")
    }
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- create with git source / project -------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "create with a git source: clone, sources JSON, content refusal, patch export and project_id absence" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-create-git")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let fixture = gs_fixture(home, "repo")
  let config = files_socket_config(home, key_file)
  let launcher = gs_launcher(home, config)
  let token = Some(TOKEN)
  with_configured_app(config, launcher, port => {
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"inspect the repo\",\"session\":\"s-repo\",\"allow_shell\":true,\"sources\":[{\"kind\":\"git\",\"url\":" +
        @json.Json::string(fixture.url).stringify() +
        "}]}",
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    let handle = as_object(parse_json(created.body))
    assert_eq(field_string(handle, "session"), "s-repo")
    assert_true(!handle.contains("project_id"))
    assert_true(!handle.contains("replayed"))
    // Seed is the cloned repo (incl. .git), mode repo and one git source row.
    assert_eq(
      gs_read_text(files_path(home, "workspaces/s-repo/README.md")),
      "hello repo\n",
    )
    assert_true(files_exists(files_path(home, "workspaces/s-repo/.git")))
    assert_true(files_exists(files_path(home, "workspaces/s-repo/app.txt")))
    assert_eq(files_db_mode(home, "s-repo"), Some("repo"))
    assert_eq(files_db_sources(home, "s-repo").length(), 1)
    assert_true(files_audited(home, "attach", "s-repo", true))
    assert_true(files_audited(home, "launch", "s-repo", true))
    // GET /sources: git entry with url/commit and no ref key; uploads have none.
    let sources = request_ok(
      port,
      "GET",
      "/api/sessions/s-repo/sources",
      token,
      None,
      None,
    )
    assert_eq(sources.status, 200, msg=sources.body)
    let items = as_array(
      as_object(parse_json(sources.body)).get("sources").unwrap(),
    )
    assert_eq(items.length(), 1)
    let item = as_object(items[0])
    let sid = field_string(item, "id")
    assert_true(sid.has_prefix("src_"))
    assert_eq(field_string(item, "kind"), "git")
    assert_eq(field_string(item, "title"), "repo")
    assert_eq(field_string(item, "path"), "")
    assert_eq(field_int(item, "bytes"), 0)
    assert_eq(field_string(item, "sha256"), "")
    assert_eq(field_string(item, "original_name"), fixture.url)
    assert_eq(field_string(item, "url"), fixture.url)
    assert_eq(field_string(item, "commit"), fixture.c2)
    assert_true(!item.contains("ref"))
    // Source content (GET and HEAD) refuses a git source with 400 and the exact message.
    for verb in ["GET", "HEAD"] {
      let content = request_ok(
        port,
        verb,
        "/api/sessions/s-repo/sources/" + sid + "/content",
        token,
        None,
        None,
      )
      assert_eq(content.status, 400, msg=verb + ": " + content.body)
      if verb == "GET" {
        assert_eq(
          files_error(content),
          "source \"" + sid + "\" is a git repository, not a downloadable file",
        )
      }
    }
    // Session list/detail carry no project_id for a plain repo session.
    let detail = request_ok(
      port,
      "GET",
      "/api/sessions/s-repo",
      token,
      None,
      None,
    )
    assert_eq(detail.status, 200, msg=detail.body)
    assert_true(!as_object(parse_json(detail.body)).contains("project_id"))
    let listed = request_ok(port, "GET", "/api/sessions", token, None, None)
    let mut found = false
    for row in as_array(parse_json(listed.body)) {
      let obj = as_object(row)
      if field_string(obj, "session") == "s-repo" {
        found = true
        assert_true(!obj.contains("project_id"))
      }
    }
    assert_true(found)
    // Export patch: 404 before the host writes workspace.diff, then headers + body, HEAD.
    let no_diff = request_ok(
      port,
      "GET",
      "/api/sessions/s-repo/export/patch",
      token,
      None,
      None,
    )
    assert_eq(no_diff.status, 404, msg=no_diff.body)
    assert_eq(
      files_error(no_diff),
      "no diff has been written for session \"s-repo\" yet",
    )
    write_at(
      files_path(home, "ephemeral/s-repo/workspace.diff"),
      "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-hi\n+hello\n",
    )
    let audit_before = files_audit_rows(home).length()
    let patch = request_ok(
      port,
      "GET",
      "/api/sessions/s-repo/export/patch",
      token,
      None,
      None,
    )
    assert_eq(patch.status, 200, msg=patch.body)
    assert_eq(header_of(patch, "content-type"), "text/plain; charset=utf-8")
    assert_eq(header_of(patch, "x-content-type-options"), "nosniff")
    assert_eq(
      header_of(patch, "content-disposition"),
      "attachment; filename=\"limes-s-repo.patch\"",
    )
    assert_eq(
      patch.body,
      "--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-hi\n+hello\n",
    )
    assert_eq(files_audit_rows(home).length(), audit_before)
    let head = request_ok(
      port,
      "HEAD",
      "/api/sessions/s-repo/export/patch",
      token,
      None,
      None,
    )
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    assert_eq(
      header_of(head, "content-length"),
      patch.body.length().to_string(),
    )
    assert_eq(
      header_of(head, "content-disposition"),
      "attachment; filename=\"limes-s-repo.patch\"",
    )
    // Export is unaudited; unknown session is 404.
    let unknown_patch = request_ok(
      port,
      "GET",
      "/api/sessions/nope/export/patch",
      token,
      None,
      None,
    )
    assert_eq(unknown_patch.status, 404, msg=unknown_patch.body)
    assert_eq(files_audit_rows(home).length(), audit_before)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "create with a project: project.md, project_id in list/detail, project delete keeps the session" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-create-project")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let fixture = gs_fixture(home, "proj")
  let config = files_socket_config(home, key_file)
  let launcher = gs_launcher(home, config)
  let token = Some(TOKEN)
  with_configured_app(config, launcher, port => {
    let instructions = "# Project notes\n\nRead README.md first.\n"
    let created_project = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      Some("application/json"),
      Some(gs_project_body("Docs", fixture.url, Some("main"), instructions)),
    )
    assert_eq(created_project.status, 201, msg=created_project.body)
    let pid = field_string(
      as_object(
        as_object(parse_json(created_project.body)).get("project").unwrap(),
      ),
      "id",
    )
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"work on project\",\"session\":\"s-proj\",\"project_id\":" +
        @json.Json::string(pid).stringify() +
        ",\"allow_shell\":true}",
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    let handle = as_object(parse_json(created.body))
    assert_eq(field_string(handle, "session"), "s-proj")
    assert_true(!handle.contains("project_id"))
    // project.md is verbatim on the human channel, 0644; the repo seed is cloned.
    let project_md = files_path(home, "human/s-proj/project.md")
    assert_eq(gs_read_text(project_md), instructions)
    assert_eq(
      gs_read_text(files_path(home, "workspaces/s-proj/README.md")),
      "hello repo\n",
    )
    assert_eq(files_db_mode(home, "s-proj"), Some("repo"))
    assert_true(files_audited(home, "attach", "s-proj", true))
    // Launch record links the project.
    let record = match @launcher.read_launch(home, "s-proj") {
      Ok(Some(value)) => value
      Ok(None) => fail("launch record missing")
      Err(error) => fail("read_launch failed: " + error)
    }
    assert_eq(record.project_id, Some(pid))
    // Detail and list expose project_id only for this session.
    let detail = request_ok(
      port,
      "GET",
      "/api/sessions/s-proj",
      token,
      None,
      None,
    )
    assert_eq(detail.status, 200, msg=detail.body)
    assert_eq(
      field_string(as_object(parse_json(detail.body)), "project_id"),
      pid,
    )
    write_at(
      files_path(home, "sessions/plain/meta.json"),
      "{\"session\":\"plain\",\"status\":\"done\",\"task\":\"t\",\"started\":\"epoch:1\"}",
    )
    let listed = request_ok(port, "GET", "/api/sessions", token, None, None)
    let mut saw_project = false
    let mut saw_plain = false
    for row in as_array(parse_json(listed.body)) {
      let obj = as_object(row)
      if field_string(obj, "session") == "s-proj" {
        saw_project = true
        assert_eq(field_string(obj, "project_id"), pid)
      }
      if field_string(obj, "session") == "plain" {
        saw_plain = true
        assert_true(!obj.contains("project_id"))
      }
    }
    assert_true(saw_project)
    assert_true(saw_plain)
    // Deleting the project keeps the session, seed, project.md and source rows.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/projects/" + pid,
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    assert_eq(
      request_ok(port, "GET", "/api/sessions/s-proj", token, None, None).status,
      200,
    )
    assert_true(files_exists(project_md))
    assert_true(files_exists(files_path(home, "workspaces/s-proj/.git")))
    assert_eq(files_db_sources(home, "s-proj").length(), 1)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "create source rules: mixed, unknown project, multiple/unknown kinds, tool-first, capability and URL/ref" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-create-rules")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let fixture = gs_fixture(home, "rules")
  let config = files_socket_config(home, key_file)
  let launcher = gs_launcher(home, config)
  let token = Some(TOKEN)
  let body_with = fn(inner : String) -> String {
    "{\"task\":\"t\",\"session\":\"s-bad\",\"allow_shell\":true," + inner + "}"
  }
  with_configured_app(config, launcher, port => {
    // project_id + sources are mutually exclusive (400, no audit, no seed).
    let project = request_ok(
      port,
      "POST",
      "/api/projects",
      token,
      Some("application/json"),
      Some(gs_project_body("P", fixture.url, None, "notes")),
    )
    assert_eq(project.status, 201, msg=project.body)
    let pid = field_string(
      as_object(as_object(parse_json(project.body)).get("project").unwrap()),
      "id",
    )
    let mix = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        body_with(
          "\"project_id\":" +
          @json.Json::string(pid).stringify() +
          ",\"sources\":[{\"kind\":\"git\",\"url\":" +
          @json.Json::string(fixture.url).stringify() +
          "}]",
        ),
      ),
    )
    assert_eq(mix.status, 400, msg=mix.body)
    assert_true(files_error(mix).contains("project_id cannot be combined"))
    // Unknown project is 400.
    let unknown = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(body_with("\"project_id\":\"prj_" + "0".repeat(24) + "\"")),
    )
    assert_eq(unknown.status, 400, msg=unknown.body)
    assert_true(files_error(unknown).contains("does not exist"))
    // Mixed uploads + git is 400; two git sources is 400; unknown kind is 400.
    let mixed_sources = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        body_with(
          "\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"up_" +
          "0".repeat(24) +
          "\"},{\"kind\":\"git\",\"url\":" +
          @json.Json::string(fixture.url).stringify() +
          "}]",
        ),
      ),
    )
    assert_eq(mixed_sources.status, 400, msg=mixed_sources.body)
    assert_true(
      files_error(mixed_sources).contains("cannot mix a git repository"),
    )
    let two_git = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        body_with(
          "\"sources\":[{\"kind\":\"git\",\"url\":" +
          @json.Json::string(fixture.url).stringify() +
          "},{\"kind\":\"git\",\"url\":" +
          @json.Json::string(fixture.url).stringify() +
          "}]",
        ),
      ),
    )
    assert_eq(two_git.status, 400, msg=two_git.body)
    assert_true(files_error(two_git).contains("at most one git repository"))
    let unknown_kind = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        body_with(
          "\"sources\":[{\"kind\":\"svn\",\"url\":\"https://example.com/x\"}]",
        ),
      ),
    )
    assert_eq(unknown_kind.status, 400, msg=unknown_kind.body)
    assert_true(files_error(unknown_kind).contains("is not supported"))
    // Tool-first git/project: the same allow_shell refusal.
    let tool_git = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"t\",\"session\":\"s-tool\",\"sources\":[{\"kind\":\"git\",\"url\":" +
        @json.Json::string(fixture.url).stringify() +
        "}]}",
      ),
    )
    assert_eq(tool_git.status, 400, msg=tool_git.body)
    assert_true(files_error(tool_git).contains("allow_shell"))
    assert_true(files_error(tool_git).contains("Run commands"))
    let tool_project = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"t\",\"session\":\"s-tool2\",\"project_id\":" +
        @json.Json::string(pid).stringify() +
        "}",
      ),
    )
    assert_eq(tool_project.status, 400, msg=tool_project.body)
    assert_true(files_error(tool_project).contains("Run commands"))
    // Bad URL/ref are 400 before any clone.
    for url in ["ssh://git@example.com/x.git", "git@example.com:x.git"] {
      let bad_url = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(
          body_with(
            "\"sources\":[{\"kind\":\"git\",\"url\":" +
            @json.Json::string(url).stringify() +
            "}]",
          ),
        ),
      )
      assert_eq(bad_url.status, 400, msg=bad_url.body)
      assert_true(files_error(bad_url).has_prefix("invalid repository URL: "))
    }
    let bad_ref = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        body_with(
          "\"sources\":[{\"kind\":\"git\",\"url\":" +
          @json.Json::string(fixture.url).stringify() +
          ",\"ref\":\"-bad\"}]",
        ),
      ),
    )
    assert_eq(bad_ref.status, 400, msg=bad_ref.body)
    assert_true(files_error(bad_ref).has_prefix("invalid repository ref: "))
    // Nothing above materialized a seed or wrote a git source row.
    for session in ["s-bad", "s-tool", "s-tool2"] {
      assert_true(!files_exists(files_path(home, "workspaces/" + session)))
      assert_eq(files_db_sources(home, session).length(), 0)
    }
  })
  // Capability off: disabled launcher or K8s without the shared state claim -> 400.
  for capability_config in [files_k8s_config(home, key_file, None)] {
    with_configured_app(capability_config, @launcher.Launcher::Noop, port => {
      let off = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(
          body_with(
            "\"sources\":[{\"kind\":\"git\",\"url\":" +
            @json.Json::string(fixture.url).stringify() +
            "}]",
          ),
        ),
      )
      assert_eq(off.status, 400, msg=off.body)
      assert_true(files_error(off).contains("file sources"))
      let project_off = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(body_with("\"project_id\":\"prj_" + "0".repeat(24) + "\"")),
      )
      // Capability is checked after project existence, so use a real project id.
      assert_eq(project_off.status, 400, msg=project_off.body)
    })
  }
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- push -----------------------------------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "push: success (custom/default branch), repeat, audit and remote verification" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-push")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let fixture = gs_fixture(home, "push")
  let config = files_socket_config(home, key_file)
  let token = Some(TOKEN)
  let old_token = @env.get_env_var("LIMES_GIT_TOKEN")
  @env.set_env_var("LIMES_GIT_TOKEN", "push-http-sentinel-789")
  defer (match old_token {
    Some(v) => @env.set_env_var("LIMES_GIT_TOKEN", v)
    None => @env.unset_env_var("LIMES_GIT_TOKEN")
  })
  with_configured_app(config, gs_launcher(home, config), port => {
    // Custom branch push.
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"push me\",\"session\":\"s-push\",\"allow_shell\":true,\"sources\":[{\"kind\":\"git\",\"url\":" +
        @json.Json::string(fixture.url).stringify() +
        "}]}",
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    // The fake socket launcher seeds ephemeral/<session>/work from the repo seed.
    let work = files_path(home, "ephemeral/s-push/work")
    assert_true(files_exists(work + "/.git"))
    write_at(work + "/README.md", "hello repo\nchanged\n")
    write_at(work + "/new.txt", "new\n")
    gs_mark_done(home, "s-push")
    let pushed = request_ok(
      port,
      "POST",
      "/api/sessions/s-push/push",
      token,
      Some("application/json"),
      Some("{\"branch\":\"smoke-branch\"}"),
    )
    assert_eq(pushed.status, 200, msg=pushed.body)
    let body = as_object(parse_json(pushed.body))
    assert_eq(field_string(body, "session"), "s-push")
    assert_eq(field_string(body, "branch"), "smoke-branch")
    let commit = field_string(body, "commit")
    assert_eq(commit.length(), 40)
    assert_eq(field_bool(body, "pushed"), true)
    assert_eq(body.length(), 4)
    assert_eq(gs_remote_branch(fixture.bare, "smoke-branch"), Some(commit))
    assert_eq(
      gs_stdout(["show", "refs/heads/smoke-branch:new.txt"], Some(fixture.bare)),
      "new",
    )
    assert_eq(
      gs_stdout(
        ["log", "-1", "--format=%an|%ae|%s", "refs/heads/smoke-branch"],
        Some(fixture.bare),
      ),
      "Limes|agent@localhost|limes: session s-push",
    )
    assert_true(files_audited(home, "git_push", "s-push", true))
    assert_true(!pushed.body.contains("push-http-sentinel-789"))
    // Repeat push: same commit, still 200.
    let repeat = request_ok(
      port,
      "POST",
      "/api/sessions/s-push/push",
      token,
      Some("application/json"),
      Some("{\"branch\":\"smoke-branch\"}"),
    )
    assert_eq(repeat.status, 200, msg=repeat.body)
    assert_eq(
      field_string(as_object(parse_json(repeat.body)), "commit"),
      commit,
    )
    assert_eq(
      gs_audit_count(files_audit_rows(home), "git_push", "s-push", true),
      2,
    )
    // Default branch (empty JSON object) is `limes/<session>`.
    write_at(work + "/second.txt", "2\n")
    let default_push = request_ok(
      port,
      "POST",
      "/api/sessions/s-push/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(default_push.status, 200, msg=default_push.body)
    let default_body = as_object(parse_json(default_push.body))
    assert_eq(field_string(default_body, "branch"), "limes/s-push")
    let second_commit = field_string(default_body, "commit")
    assert_eq(
      gs_remote_branch(fixture.bare, "limes/s-push"),
      Some(second_commit),
    )
    assert_true(second_commit != commit)
    // The token sentinel is nowhere in the DB rows/audit/source JSON/response.
    let rows = @db.open_control_db(home)
    let db_ok = match rows {
      Ok(db) => {
        let sources = db.list_sources("s-push")
        let audit = db.list_audit()
        db.close()
        match (sources, audit) {
          (Ok(source_rows), Ok(audit_rows)) => {
            let mut text = ""
            for row in source_rows {
              text += row.url.unwrap_or("") + row.title + row.original_name
            }
            for row in audit_rows {
              text += row.action + row.session
            }
            !text.contains("push-http-sentinel-789")
          }
          _ => false
        }
      }
      Err(_) => false
    }
    assert_true(db_ok, msg="token sentinel absent from source rows and audit")
  })
  @env.unset_env_var("LIMES_GIT_TOKEN")
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "push: statuses for running, non-repo, missing workdir, no changes, bad body/branch and failure" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-push-status")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let fixture = gs_fixture(home, "pushstatus")
  let config = files_socket_config(home, key_file)
  let token = Some(TOKEN)
  with_configured_app(config, gs_launcher(home, config), port => {
    // Create a repo session (work copy exists; still running until marked done).
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"push statuses\",\"session\":\"s-status\",\"allow_shell\":true,\"sources\":[{\"kind\":\"git\",\"url\":" +
        @json.Json::string(fixture.url).stringify() +
        "}]}",
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    // Bad body and bad branch are 400 and not audited.
    let bad_bodies = [
      (None, None),
      (Some("application/json"), Some("not json")),
      (Some("application/json"), Some("[]")),
      (Some("application/json"), Some("{\"branch\":7}")),
      (Some("application/json"), Some("{\"branch\":\"-bad\"}")),
      (Some("application/json"), Some("{\"branch\":\"refs/heads/x\"}")),
      (Some("text/plain"), Some("{}")),
    ]
    for (ct, body) in bad_bodies {
      let bad = request_ok(
        port, "POST", "/api/sessions/s-status/push", token, ct, body,
      )
      assert_eq(bad.status, 400, msg=bad.body)
    }
    assert_eq(files_audit_rows(home).length(), 2) // attach + launch from create only
    // Running session -> 409, audited false.
    let running = request_ok(
      port,
      "POST",
      "/api/sessions/s-status/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(running.status, 409, msg=running.body)
    assert_eq(
      files_error(running),
      "session \"s-status\" is still running: stop it before pushing",
    )
    assert_true(files_audited(home, "git_push", "s-status", false))
    // No changes once finished -> 409 no-changes; still audited false.
    gs_mark_done(home, "s-status")
    let no_changes = request_ok(
      port,
      "POST",
      "/api/sessions/s-status/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(no_changes.status, 409, msg=no_changes.body)
    assert_true(
      files_error(no_changes).has_prefix(
        "no changes to push: session \"s-status\" has no commits or working-tree changes beyond ",
      ),
    )
    assert_eq(gs_remote_branch(fixture.bare, "limes/s-status"), None)
    // Non-repo session -> 409; audited false.
    let plain = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"plain\",\"session\":\"s-plain\"}"),
    )
    assert_eq(plain.status, 201, msg=plain.body)
    gs_mark_done(home, "s-plain")
    let no_repo = request_ok(
      port,
      "POST",
      "/api/sessions/s-plain/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(no_repo.status, 409, msg=no_repo.body)
    assert_eq(
      files_error(no_repo),
      "session \"s-plain\" has no git repository source",
    )
    assert_true(files_audited(home, "git_push", "s-plain", false))
    // Missing workdir -> 409.
    @fs.remove(
      files_path(home, "ephemeral/s-status/work"),
      recursive=true,
      allow_missing=true,
    ) catch {
      _ => ()
    }
    write_at(
      files_path(home, "sessions/s-status/meta.json"),
      "{\"session\":\"s-status\",\"status\":\"done\",\"task\":\"t\",\"started\":\"epoch:1\"}",
    )
    let gone = request_ok(
      port,
      "POST",
      "/api/sessions/s-status/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(gone.status, 409, msg=gone.body)
    assert_eq(
      files_error(gone),
      "the working copy for session \"s-status\" is gone; nothing to push",
    )
    // Unknown session -> 404, not audited.
    let audit_before = files_audit_rows(home).length()
    let unknown = request_ok(
      port,
      "POST",
      "/api/sessions/nope/push",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(unknown.status, 404, msg=unknown.body)
    assert_eq(files_audit_rows(home).length(), audit_before)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
