///|
/// HTTP tests for the P1a human-files surface: exact route matching/Allow/405/404,
/// upload -> attach -> list, audit rows, capability/scope/K8s-claim checks, not-running
/// and conflict statuses, staging retention/cleanup and body validation.

///|
fn hf_k8s_config(
  home : String,
  key_file : String,
  human_pvc : String?,
) -> @core.Config {
  let command = home + "/kubectl"
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("k8s")
      "LIMES_LAUNCHER_CMD" => Some(command)
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_LAUNCHER_NAMESPACE" => Some("limes")
      "LIMES_LAUNCHER_STATE_PVC" => Some("limes-state")
      "LIMES_LAUNCHER_HUMAN_PVC" =>
        match human_pvc {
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
async fn hf_stage_upload(home : String, name : String, text : String) -> String {
  let limits = @launcher.FileLimits::default()
  let ticket = match
    @launcher.upload_begin(home, name, text.length().to_int64(), None, limits) {
    Ok(value) => value
    Err(error) => abort("upload_begin failed: " + error)
  }
  if text.length() > 0 {
    match
      @launcher.upload_append(
        home,
        ticket.upload_id,
        @utf8.encode(text),
        limits,
      ) {
      Ok(_) => ()
      Err(error) => abort("upload_append failed: " + error)
    }
  }
  match @launcher.upload_finish(home, ticket.upload_id, limits) {
    Ok(_) => ticket.upload_id
    Err(error) => abort("upload_finish failed: " + error)
  }
}

///|
async fn hf_post(
  port : UInt16,
  session : String,
  upload_id : String,
  token : String?,
) -> Resp {
  request_ok(
    port,
    "POST",
    "/api/sessions/" + session + "/human-files",
    token,
    Some("application/json"),
    Some("{\"upload_id\":\"" + upload_id + "\"}"),
  )
}

///|
fn hf_rows(home : String, session : String) -> Array[@db.HumanFileRow] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.list_human_files(session) {
    Ok(rows) => rows
    Err(error) => abort("could not read the human file rows: " + error)
  }
}

///|
fn hf_audit_count(
  rows : Array[@db.AuditRow],
  action : String,
  session : String,
  ok : Bool,
) -> Int32 {
  let mut count = 0
  for row in rows {
    if row.action == action && row.session == session && row.ok == ok {
      count += 1
    }
  }
  count
}

///|
test "human-files: exact route matching, Allow header and catch-all 404" {
  let route = match_route("/api/sessions/demo/human-files")
  assert_true(route.kind is SessionHumanFiles)
  assert_eq(route.raw_id, "demo")
  assert_eq(route.allow, "GET,POST")
  assert_eq(route_allows(route, @http.Get), true)
  assert_eq(route_allows(route, @http.Post), true)
  assert_eq(route_allows(route, @http.Head), false)
  assert_eq(route_allows(route, @http.Put), false)
  assert_eq(route_allows(route, @http.Delete), false)
  // An empty id segment matches the suffixed route (then the handler refuses it as 400).
  assert_true(
    match_route("/api/sessions//human-files").kind is SessionHumanFiles,
  )
  // Trailing slash and extra segments fall to the GET/HEAD catch-all, not this route.
  for
    path in [
      "/api/sessions/demo/human-files/", "/api/sessions/demo/human-files/extra",
      "/api/sessions/demo/human-files/up_1",
    ] {
    assert_true(match_route(path).kind is Static, msg=path)
    assert_eq(route_allows(match_route(path), @http.Post), false, msg=path)
  }
}

///|
async test "human-files: upload -> attach -> list, audit, storage and no side effects" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_write_launch(home, "hf-http", false)
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Attach one file through the normal staged upload flow.
      let upload_id = files_upload_text(port, "human-note.txt", "human note\n")
      let attached = hf_post(port, "hf-http", upload_id, token)
      assert_eq(attached.status, 201, msg=attached.body)
      let body = as_object(parse_json(attached.body))
      let file = as_object(body.get("file").unwrap())
      let file_id = field_string(file, "id")
      assert_true(file_id.has_prefix("hf_"))
      assert_eq(file_id.length(), 27)
      assert_eq(field_string(file, "name"), "human-note.txt")
      assert_eq(field_string(file, "path"), "/human/files/human-note.txt")
      assert_eq(field_int(file, "bytes"), 11)
      assert_eq(field_string(file, "sha256"), files_sha256("human note\n"))
      assert_true(field_int(file, "created_at") > 0)
      assert_eq(file.length(), 6)
      // Host file and DB row exist; staging is consumed; no inbox message or source row.
      assert_eq(
        read_text_or_empty(
          files_path(home, "human/hf-http/files/human-note.txt"),
        ),
        "human note\n",
      )
      assert_eq(hf_rows(home, "hf-http").length(), 1)
      assert_eq(hf_rows(home, "hf-http")[0].id, file_id)
      assert_eq(files_exists(files_path(home, "uploads/" + upload_id)), false)
      assert_eq(
        files_exists(files_path(home, "human/hf-http/inbox.jsonl")),
        false,
      )
      assert_eq(files_db_mode(home, "hf-http"), None)
      assert_eq(files_db_sources(home, "hf-http").length(), 0)
      assert_true(files_audited(home, "human_file", "hf-http", true))
      let audit_after_attach = files_audit_rows(home).length()
      assert_eq(audit_after_attach, 1)
      // GET lists the file; it is unaudited and returns the same shape.
      let listed = request_ok(
        port,
        "GET",
        "/api/sessions/hf-http/human-files",
        token,
        None,
        None,
      )
      assert_eq(listed.status, 200, msg=listed.body)
      let listed_body = as_object(parse_json(listed.body))
      assert_eq(field_string(listed_body, "session"), "hf-http")
      let items = as_array(listed_body.get("files").unwrap())
      assert_eq(items.length(), 1)
      let item = as_object(items[0])
      assert_eq(field_string(item, "id"), file_id)
      assert_eq(field_string(item, "path"), "/human/files/human-note.txt")
      assert_eq(files_audit_rows(home).length(), audit_after_attach)
      // A second nested file appends in insertion order.
      let second_id = files_upload_text(port, "docs/plan.md", "# Plan\n")
      let second = hf_post(port, "hf-http", second_id, token)
      assert_eq(second.status, 201, msg=second.body)
      let again = request_ok(
        port,
        "GET",
        "/api/sessions/hf-http/human-files",
        token,
        None,
        None,
      )
      let again_items = as_array(
        as_object(parse_json(again.body)).get("files").unwrap(),
      )
      assert_eq(again_items.length(), 2)
      assert_eq(
        field_string(as_object(again_items[0]), "name"),
        "human-note.txt",
      )
      assert_eq(field_string(as_object(again_items[1]), "name"), "docs/plan.md")
      assert_eq(
        field_string(as_object(again_items[1]), "path"),
        "/human/files/docs/plan.md",
      )
      assert_eq(
        read_text_or_empty(files_path(home, "human/hf-http/files/docs/plan.md")),
        "# Plan\n",
      )
      assert_eq(files_exists(files_path(home, "uploads/" + second_id)), false)
      assert_eq(hf_rows(home, "hf-http").length(), 2)
    },
  )
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "human-files: auth-before-404/405 and handler 404/400 edges" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files-edges")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_write_launch(home, "hf-edge", false)
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Auth comes before 404/405: no token on the route, an unknown suffix or the
      // trailing-slash catch-all is still 401 (with the route's Allow on wrong methods).
      for
        (verb, path) in [
          ("GET", "/api/sessions/hf-edge/human-files"),
          ("POST", "/api/sessions/hf-edge/human-files"),
          ("PUT", "/api/sessions/hf-edge/human-files"),
          ("GET", "/api/sessions/hf-edge/human-files/"),
          ("GET", "/api/sessions/hf-edge/human-files/extra"),
        ] {
        let unauth = request_ok(port, verb, path, None, None, None)
        assert_eq(unauth.status, 401, msg=verb + " " + path)
        assert_eq(header_of(unauth, "www-authenticate"), "Bearer", msg=path)
      }
      // Wrong methods on the exact route get 405 with the exact Allow: GET,POST.
      for verb in ["PUT", "DELETE", "HEAD"] {
        let wrong = request_ok(
          port,
          verb,
          "/api/sessions/hf-edge/human-files",
          token,
          None,
          None,
        )
        assert_eq(wrong.status, 405, msg=verb)
        assert_eq(header_of(wrong, "allow"), "GET,POST", msg=verb)
      }
      // Trailing slash and extra segments are 404 for GET with a token.
      for
        path in [
          "/api/sessions/hf-edge/human-files/", "/api/sessions/hf-edge/human-files/extra",
        ] {
        let missing = request_ok(port, "GET", path, token, None, None)
        assert_eq(missing.status, 404, msg=path)
      }
      // Unknown session -> 404; malformed session id -> 400.
      let unknown = request_ok(
        port,
        "GET",
        "/api/sessions/nope/human-files",
        token,
        None,
        None,
      )
      assert_eq(unknown.status, 404, msg=unknown.body)
      let bad_id = request_ok(
        port,
        "GET",
        "/api/sessions/bad..id/human-files",
        token,
        None,
        None,
      )
      assert_eq(bad_id.status, 400, msg=bad_id.body)
      // POST to an unknown session is 404 and writes no audit row.
      let upload_id = hf_stage_upload(home, "note.txt", "note")
      let unknown_post = hf_post(port, "nope", upload_id, token)
      assert_eq(unknown_post.status, 404, msg=unknown_post.body)
      assert_eq(
        hf_audit_count(files_audit_rows(home), "human_file", "nope", false),
        0,
      )
    },
  )
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "human-files: body validation, capability off and failed-attempt auditing" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files-body")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_write_launch(home, "hf-body", false)
  let upload_id = hf_stage_upload(home, "body.txt", "body")
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Malformed bodies are 400 before any attempt: no audit row.
      let bad_bodies : Array[(String?, String?)] = [
        (None, None),
        (Some("application/json"), Some("not json")),
        (Some("application/json"), Some("[]")),
        (Some("application/json"), Some("{}")),
        (Some("application/json"), Some("{\"upload_id\":7}")),
        (Some("text/plain"), Some("{\"upload_id\":\"" + upload_id + "\"}")),
      ]
      for (content_type, body) in bad_bodies {
        let bad = request_ok(
          port, "POST", "/api/sessions/hf-body/human-files", token, content_type,
          body,
        )
        assert_eq(bad.status, 400, msg=bad.body)
        assert_eq(files_audit_rows(home).length(), 0)
      }
      // An unknown or malformed upload id reaches the attempt: 400 and human_file ok=false.
      let unknown = hf_post(port, "hf-body", "up_" + "0".repeat(24), token)
      assert_eq(unknown.status, 400, msg=unknown.body)
      assert_true(files_error(unknown).contains("human file upload"))
      assert_eq(
        hf_audit_count(files_audit_rows(home), "human_file", "hf-body", false),
        1,
      )
      let malformed = hf_post(port, "hf-body", "not-an-id", token)
      assert_eq(malformed.status, 400, msg=malformed.body)
      assert_eq(
        hf_audit_count(files_audit_rows(home), "human_file", "hf-body", false),
        2,
      )
      // The staged upload is still there and the session's files are unchanged.
      assert_eq(files_exists(files_path(home, "uploads/" + upload_id)), true)
      assert_eq(hf_rows(home, "hf-body").length(), 0)
    },
  )
  // Capability off: POST is refused with the file-store capability message and no audit.
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let off = hf_post(port, "hf-body", upload_id, token)
    assert_eq(off.status, 400, msg=off.body)
    assert_true(files_error(off).contains("file sources"))
    assert_eq(
      hf_audit_count(files_audit_rows(home), "human_file", "hf-body", false),
      2,
    )
    assert_eq(files_exists(files_path(home, "uploads/" + upload_id)), true)
    // GET does not need the files capability: the session is visible and lists [].
    let listed = request_ok(
      port,
      "GET",
      "/api/sessions/hf-body/human-files",
      token,
      None,
      None,
    )
    assert_eq(listed.status, 200, msg=listed.body)
    assert_eq(
      as_array(as_object(parse_json(listed.body)).get("files").unwrap()).length(),
      0,
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "human-files: not running, duplicate conflict, audit false and staging retention" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files-conflict")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_write_launch(home, "hf-run", false)
  files_write_launch(home, "hf-done", true)
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Duplicate name: first succeeds, second is 409 (and audited false); the second
      // staging upload is retained and the existing file is untouched.
      let first_id = files_upload_text(port, "dup.txt", "first")
      let first = hf_post(port, "hf-run", first_id, token)
      assert_eq(first.status, 201, msg=first.body)
      let second_id = files_upload_text(port, "dup.txt", "second")
      let duplicate = hf_post(port, "hf-run", second_id, token)
      assert_eq(duplicate.status, 409, msg=duplicate.body)
      assert_true(
        files_error(duplicate).contains(
          "a human file named \"dup.txt\" already exists",
        ),
      )
      assert_eq(hf_rows(home, "hf-run").length(), 1)
      assert_eq(
        read_text_or_empty(files_path(home, "human/hf-run/files/dup.txt")),
        "first",
      )
      assert_eq(files_exists(files_path(home, "uploads/" + second_id)), true)
      assert_eq(files_exists(files_path(home, "uploads/" + first_id)), false)
      let audit = files_audit_rows(home)
      assert_eq(hf_audit_count(audit, "human_file", "hf-run", true), 1)
      assert_eq(hf_audit_count(audit, "human_file", "hf-run", false), 1)

      // Not running (stopped launch record): 409, no file/row, staging kept, audited false.
      let stopped_id = files_upload_text(port, "late.txt", "late")
      let stopped = hf_post(port, "hf-done", stopped_id, token)
      assert_eq(stopped.status, 409, msg=stopped.body)
      assert_true(
        files_error(stopped).contains("human files need a running session:"),
      )
      assert_eq(hf_rows(home, "hf-done").length(), 0)
      assert_eq(
        files_exists(files_path(home, "human/hf-done/files/late.txt")),
        false,
      )
      assert_eq(files_exists(files_path(home, "uploads/" + stopped_id)), true)
      let audit2 = files_audit_rows(home)
      assert_eq(hf_audit_count(audit2, "human_file", "hf-done", false), 1)

      // A naturally finished session (terminal meta.json) is not running either.
      files_write_launch(home, "hf-finished", false)
      write_at(
        files_path(home, "sessions/hf-finished/meta.json"),
        "{\"session\":\"hf-finished\",\"status\":\"done\"}",
      )
      let finished_id = files_upload_text(port, "done.txt", "done")
      let finished = hf_post(port, "hf-finished", finished_id, token)
      assert_eq(finished.status, 409, msg=finished.body)
      assert_true(
        files_error(finished).contains("human files need a running session:"),
      )
      assert_eq(hf_rows(home, "hf-finished").length(), 0)
      assert_eq(files_exists(files_path(home, "uploads/" + finished_id)), true)
    },
  )
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "human-files: too-large and per-file limits map to 413 and audit false" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files-limits")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_write_launch(home, "hf-limit", false)
  let upload_id = hf_stage_upload(home, "big.txt", "123456")
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Total-byte limit (source limit): 6 bytes in one file against a 5-byte cap.
      @env.set_env_var("LIMES_MAX_SESSION_SOURCE_BYTES", "5")
      defer @env.unset_env_var("LIMES_MAX_SESSION_SOURCE_BYTES")
      let total = hf_post(port, "hf-limit", upload_id, token)
      assert_eq(total.status, 413, msg=total.body)
      assert_true(
        files_error(total).contains(
          "this session's human channel would hold 6 bytes; the limit is 5",
        ),
      )
      assert_eq(
        hf_audit_count(files_audit_rows(home), "human_file", "hf-limit", false),
        1,
      )
      assert_eq(hf_rows(home, "hf-limit").length(), 0)
      assert_eq(files_exists(files_path(home, "uploads/" + upload_id)), true)
    },
  )
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // Per-file upload limit: the same 6-byte staged file against a 5-byte cap.
      @env.set_env_var("LIMES_MAX_UPLOAD_BYTES", "5")
      defer @env.unset_env_var("LIMES_MAX_UPLOAD_BYTES")
      let file = hf_post(port, "hf-limit", upload_id, token)
      assert_eq(file.status, 413, msg=file.body)
      assert_true(
        files_error(file).contains(
          "human file \"big.txt\" is 6 bytes; the upload limit is 5 bytes",
        ),
      )
      assert_eq(
        hf_audit_count(files_audit_rows(home), "human_file", "hf-limit", false),
        2,
      )
      assert_eq(hf_rows(home, "hf-limit").length(), 0)
      assert_eq(files_exists(files_path(home, "uploads/" + upload_id)), true)
    },
  )
  @env.unset_env_var("LIMES_MAX_SESSION_SOURCE_BYTES")
  @env.unset_env_var("LIMES_MAX_UPLOAD_BYTES")
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "human-files: K8s human-claim reachability matches messages (501) and a matching claim attaches" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-human-files-k8s")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  files_append_launch(
    home, "{\"ts\":100,\"session\":\"pod-ok\",\"backend\":\"k8s\",\"task\":\"ok\",\"containers\":[\"limes-pod-ok\"],\"owner\":\"operator\",\"human_claim\":\"claim-a\"}",
  )
  files_append_launch(
    home, "{\"ts\":100,\"session\":\"pod-mismatch\",\"backend\":\"k8s\",\"task\":\"bad\",\"containers\":[\"limes-pod-mismatch\"],\"owner\":\"operator\",\"human_claim\":\"claim-b\"}",
  )
  files_append_launch(
    home, "{\"ts\":100,\"session\":\"pod-no-claim\",\"backend\":\"k8s\",\"task\":\"none\",\"containers\":[\"limes-pod-no-claim\"],\"owner\":\"operator\"}",
  )
  let ok_upload = hf_stage_upload(home, "claim.txt", "claim")
  let mismatch_upload = hf_stage_upload(home, "mismatch.txt", "mismatch")
  let no_claim_upload = hf_stage_upload(home, "none.txt", "none")
  let config = hf_k8s_config(home, key_file, Some("claim-a"))
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // Mismatched and missing human_claim both answer the same 501 as POST /messages.
    let mismatch = hf_post(port, "pod-mismatch", mismatch_upload, token)
    assert_eq(mismatch.status, 501, msg=mismatch.body)
    let mismatch_error = files_error(mismatch)
    assert_true(
      mismatch_error.contains(
        "runs as a Kubernetes Pod and its human channel is not reachable from this console",
      ),
    )
    assert_true(mismatch_error.contains("human_claim \"claim-b\""))
    assert_true(mismatch_error.contains("not talked to."))
    let no_claim = hf_post(port, "pod-no-claim", no_claim_upload, token)
    assert_eq(no_claim.status, 501, msg=no_claim.body)
    assert_true(files_error(no_claim).contains("has no human_claim"))
    // Refused before the attach attempt: no audit row, no file, staging retained.
    assert_eq(files_audit_rows(home).length(), 0)
    assert_eq(hf_rows(home, "pod-mismatch").length(), 0)
    assert_eq(
      files_exists(files_path(home, "uploads/" + mismatch_upload)),
      true,
    )
    assert_eq(
      files_exists(files_path(home, "uploads/" + no_claim_upload)),
      true,
    )
    // The matching claim attaches normally on the human channel path.
    let attached = hf_post(port, "pod-ok", ok_upload, token)
    assert_eq(attached.status, 201, msg=attached.body)
    assert_eq(
      read_text_or_empty(files_path(home, "human/pod-ok/files/claim.txt")),
      "claim",
    )
    assert_eq(hf_rows(home, "pod-ok").length(), 1)
    assert_eq(
      hf_audit_count(files_audit_rows(home), "human_file", "pod-ok", true),
      1,
    )
    assert_eq(files_exists(files_path(home, "uploads/" + ok_upload)), false)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
