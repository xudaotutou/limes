///|
/// Audit read API and schema-v6 audit detail tests: exact route/Allow rules, authentication,
/// newest-first pagination (limit/before/next_before), empty legacy detail, target detail
/// recorded by the registry actions, discovery vs manual MCP update detail, and the rule that
/// secret values never reach audit rows or the read API.

///|
fn audit_seed(
  home : String,
  ts : Int64,
  action : String,
  session : String,
  ok : Bool,
  detail : String,
) -> Unit raise {
  match @db.append_audit(home, ts, "person", action, session, ok, detail~) {
    Ok(_) => ()
    Err(error) => fail("could not seed audit row: " + error)
  }
}

///|
fn audit_object(resp : Resp) -> Map[String, @json.Json] {
  as_object(parse_json(resp.body))
}

///|
fn audit_events(resp : Resp) -> Array[Map[String, @json.Json]] {
  let obj = audit_object(resp)
  let out : Array[Map[String, @json.Json]] = []
  for item in rj_array(obj, "events") {
    out.push(as_object(item))
  }
  out
}

///|
fn audit_detail_of(event : Map[String, @json.Json]) -> Map[String, @json.Json] {
  match event.get("detail") {
    Some(@json.Json::Object(detail)) => detail
    _ => abort("audit event detail is not a JSON object")
  }
}

///|
#cfg(not(platform="windows"))
fn audit_event_named(
  events : Array[Map[String, @json.Json]],
  action : String,
  name : String,
) -> Map[String, @json.Json] {
  for event in events {
    if field_string(event, "action") == action {
      let detail = audit_detail_of(event)
      match detail.get("name") {
        Some(@json.Json::String(value)) => if value == name { return event }
        _ => ()
      }
    }
  }
  abort("no audit event " + action + " targeting " + name)
}

///|
#cfg(not(platform="windows"))
fn audit_event_action(
  events : Array[Map[String, @json.Json]],
  action : String,
) -> Map[String, @json.Json] {
  for event in events {
    if field_string(event, "action") == action {
      return event
    }
  }
  abort("no audit event with action " + action)
}

///|
#cfg(not(platform="windows"))
fn audit_event_secret(
  events : Array[Map[String, @json.Json]],
  action : String,
  label : String,
) -> Map[String, @json.Json] {
  for event in events {
    if field_string(event, "action") == action {
      let detail = audit_detail_of(event)
      match detail.get("label") {
        Some(@json.Json::String(value)) => if value == label { return event }
        _ => ()
      }
    }
  }
  abort("no audit event " + action + " for secret label " + label)
}

///|
test "audit: route matches exactly with GET,HEAD and is not the static catch-all" {
  let audit = match_route("/api/audit")
  assert_true(audit.kind is Audit)
  assert_eq(audit.allow, "GET,HEAD")
  assert_eq(route_allows(audit, @http.Get), true)
  assert_eq(route_allows(audit, @http.Head), true)
  assert_eq(route_allows(audit, @http.Post), false)
  assert_eq(route_allows(audit, @http.Put), false)
  assert_eq(route_allows(audit, @http.Delete), false)
  assert_true(match_route("/api/audit/").kind is Static)
  assert_true(match_route("/api/audit/1").kind is Static)
  assert_true(match_route("/api/audit?limit=1").kind is Static)
}

///|
async test "audit API: auth, newest-first order, limit validation, before cursor and legacy detail" {
  let home = new_home("limes-console-audit-api")
  audit_seed(home, 101L, "launch", "s1", true, "")
  audit_seed(home, 102L, "provider_create", "", true, "{\"name\":\"p1\"}")
  audit_seed(
    home, 103L, "mcp_server_update", "", true, "{\"name\":\"m1\",\"source\":\"api\"}",
  )
  audit_seed(
    home, 104L, "secret_set", "", true, "{\"id\":\"sec_x\",\"kind\":\"api_key\",\"label\":\"standalone\"}",
  )
  audit_seed(home, 105L, "launch", "s2", false, "")
  audit_seed(home, 106L, "skill_delete", "", true, "{\"name\":\"alpha\"}")
  audit_seed(
    home, 107L, "toolhost_start", "", false, "{\"action\":\"start\",\"mode\":\"managed\",\"status\":\"unsupported\"}",
  )
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Auth before route/method: GET and wrong verbs need a token; 405 carries Allow.
    let unauth = request_ok(port, "GET", "/api/audit", None, None, None)
    assert_eq(unauth.status, 401)
    assert_eq(header_of(unauth, "www-authenticate"), "Bearer")
    let unauth_post = request_ok(port, "POST", "/api/audit", None, None, None)
    assert_eq(unauth_post.status, 401)
    assert_eq(header_of(unauth_post, "allow"), "GET,HEAD")
    let wrong = request_ok(port, "POST", "/api/audit", token, None, None)
    assert_eq(wrong.status, 405)
    assert_eq(header_of(wrong, "allow"), "GET,HEAD")
    assert_eq(wrong.body, "")
    let head = request_ok(port, "HEAD", "/api/audit", token, None, None)
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    assert_true(header_of(head, "content-length").length() > 0)

    // Default page: newest first, old/empty detail becomes {}, next_before null.
    let all = request_ok(port, "GET", "/api/audit", token, None, None)
    assert_eq(all.status, 200)
    let all_obj = audit_object(all)
    let events = audit_events(all)
    assert_eq(events.length(), 7)
    assert_eq(field_int(events[0], "seq"), 7)
    assert_eq(field_int(events[0], "ts"), 107)
    assert_eq(field_string(events[0], "user"), "person")
    assert_eq(field_string(events[0], "action"), "toolhost_start")
    assert_eq(field_string(events[0], "session"), "")
    assert_eq(field_bool(events[0], "ok"), false)
    let toolhost_detail = audit_detail_of(events[0])
    assert_eq(field_string(toolhost_detail, "action"), "start")
    assert_eq(field_string(toolhost_detail, "mode"), "managed")
    assert_eq(field_string(toolhost_detail, "status"), "unsupported")
    assert_eq(field_int(events[1], "seq"), 6)
    assert_eq(field_string(events[1], "action"), "skill_delete")
    assert_eq(field_string(audit_detail_of(events[1]), "name"), "alpha")
    assert_eq(field_int(events[2], "seq"), 5)
    assert_eq(field_string(events[2], "session"), "s2")
    assert_eq(audit_detail_of(events[2]).get("name"), None)
    assert_eq(field_int(events[3], "seq"), 4)
    assert_eq(field_string(audit_detail_of(events[3]), "id"), "sec_x")
    assert_eq(field_int(events[4], "seq"), 3)
    assert_eq(field_string(audit_detail_of(events[4]), "source"), "api")
    assert_eq(field_int(events[5], "seq"), 2)
    assert_eq(field_string(audit_detail_of(events[5]), "name"), "p1")
    // The oldest row has legacy empty detail; the response projects it as {}.
    assert_eq(field_int(events[6], "seq"), 1)
    assert_eq(field_string(events[6], "action"), "launch")
    assert_eq(audit_detail_of(events[6]).get("name"), None)
    assert_true(field_is_null(all_obj, "next_before"))

    // limit: invalid values are 400; a positive value pages newest-first.
    for
      bad in [
        "limit=abc", "limit=0", "limit=-1", "limit=", "limit=1.5", "limit=501x",
        "limit=%20",
      ] {
      let resp = request_ok(port, "GET", "/api/audit?" + bad, token, None, None)
      assert_eq(resp.status, 400, msg=bad)
    }
    let page1 = request_ok(port, "GET", "/api/audit?limit=2", token, None, None)
    assert_eq(page1.status, 200)
    let page1_events = audit_events(page1)
    assert_eq(page1_events.length(), 2)
    assert_eq(field_int(page1_events[0], "seq"), 7)
    assert_eq(field_int(page1_events[1], "seq"), 6)
    assert_eq(field_int(audit_object(page1), "next_before"), 6)
    let page2 = request_ok(
      port,
      "GET",
      "/api/audit?limit=2&before=6",
      token,
      None,
      None,
    )
    let page2_events = audit_events(page2)
    assert_eq(page2_events.length(), 2)
    assert_eq(field_int(page2_events[0], "seq"), 5)
    assert_eq(field_int(page2_events[1], "seq"), 4)
    assert_eq(field_int(audit_object(page2), "next_before"), 4)
    let page3 = request_ok(
      port,
      "GET",
      "/api/audit?limit=2&before=4",
      token,
      None,
      None,
    )
    let page3_events = audit_events(page3)
    assert_eq(page3_events.length(), 2)
    assert_eq(field_int(page3_events[0], "seq"), 3)
    assert_eq(field_int(page3_events[1], "seq"), 2)
    assert_eq(field_int(audit_object(page3), "next_before"), 2)
    let last = request_ok(
      port,
      "GET",
      "/api/audit?limit=2&before=2",
      token,
      None,
      None,
    )
    let last_events = audit_events(last)
    assert_eq(last_events.length(), 1)
    assert_eq(field_int(last_events[0], "seq"), 1)
    assert_true(field_is_null(audit_object(last), "next_before"))
    // before is exclusive: before=0 returns nothing, before=5 skips seq 5 and newer.
    let none = request_ok(
      port,
      "GET",
      "/api/audit?limit=2&before=0",
      token,
      None,
      None,
    )
    assert_eq(none.status, 200)
    assert_eq(audit_events(none).length(), 0)
    assert_true(field_is_null(audit_object(none), "next_before"))
    let older = request_ok(
      port,
      "GET",
      "/api/audit?limit=100&before=5",
      token,
      None,
      None,
    )
    let older_events = audit_events(older)
    assert_eq(older_events.length(), 4)
    assert_eq(field_int(older_events[0], "seq"), 4)
    assert_eq(field_int(older_events[3], "seq"), 1)
    assert_true(field_is_null(audit_object(older), "next_before"))
    // Invalid cursors are 400; the largest signed 64-bit cursor is valid.
    for
      bad in [
        "before=abc", "before=-1", "before=", "before=1.5", "before=9223372036854775808",
        "before=%20",
      ] {
      let resp = request_ok(port, "GET", "/api/audit?" + bad, token, None, None)
      assert_eq(resp.status, 400, msg=bad)
    }
    let huge = request_ok(
      port,
      "GET",
      "/api/audit?before=9223372036854775807",
      token,
      None,
      None,
    )
    assert_eq(huge.status, 200)
    assert_eq(audit_events(huge).length(), 7)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "audit API: limit above 500 clamps to 500 and next_before continues" {
  let home = new_home("limes-console-audit-clamp")
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("open audit db: " + error)
  }
  for i in 1..<503 {
    match db.append_audit(i.to_int64(), "person", "launch", "s", true) {
      Ok(_) => ()
      Err(error) => abort("seed audit: " + error)
    }
  }
  db.close()
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let resp = request_ok(
      port,
      "GET",
      "/api/audit?limit=99999",
      token,
      None,
      None,
    )
    assert_eq(resp.status, 200)
    let events = audit_events(resp)
    assert_eq(events.length(), 500)
    assert_eq(field_int(events[0], "seq"), 502)
    assert_eq(field_int(events[499], "seq"), 3)
    assert_eq(field_int(audit_object(resp), "next_before"), 3)
    let next = request_ok(
      port,
      "GET",
      "/api/audit?limit=99999&before=3",
      token,
      None,
      None,
    )
    let rest = audit_events(next)
    assert_eq(rest.length(), 2)
    assert_eq(field_int(rest[0], "seq"), 2)
    assert_eq(field_int(rest[1], "seq"), 1)
    assert_true(field_is_null(audit_object(next), "next_before"))
    // limit=501 is accepted (clamped), not refused.
    let edge = request_ok(
      port,
      "GET",
      "/api/audit?limit=501",
      token,
      None,
      None,
    )
    assert_eq(edge.status, 200)
    assert_eq(audit_events(edge).length(), 500)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "audit API: registry actions record target detail and never secret values" {
  let home = new_home("limes-console-audit-registry-detail")
  let config = registry_config(home, [
    ("LIMES_TOOLHOST_URL", "http://127.0.0.1:19876"),
  ])
  let provider_secret = "sk-audit-provider-sentinel-7f3a"
  let rotated_secret = "sk-audit-rotated-sentinel-9c2d"
  let standalone_secret = "audit-standalone-secret-sentinel-4e1b"
  let mcp_secret = "mcp-audit-sentinel-8a5c"
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Provider create/update/delete with inline (write-only) credentials.
    let created = reg_json(
      port,
      "POST",
      "/api/providers",
      token,
      "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\",\"credential\":{\"label\":\"p1 key\",\"value\":\"" +
      provider_secret +
      "\"}}",
    )
    assert_eq(created.status, 201, msg=created.body)
    let updated = reg_json(
      port,
      "PUT",
      "/api/providers/p1",
      token,
      "{\"base_url\":\"https://p1.example/v2\",\"credential\":{\"label\":\"p1 key two\",\"value\":\"" +
      rotated_secret +
      "\"}}",
    )
    assert_eq(updated.status, 200, msg=updated.body)
    let defaulted = request_ok(
      port,
      "POST",
      "/api/providers/p1/default",
      token,
      None,
      None,
    )
    assert_eq(defaulted.status, 200, msg=defaulted.body)
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/providers/p1",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)

    // Standalone secret set/delete.
    let secret_resp = reg_json(
      port,
      "POST",
      "/api/secrets",
      token,
      "{\"kind\":\"api_key\",\"label\":\"standalone-audit\",\"value\":\"" +
      standalone_secret +
      "\"}",
    )
    assert_eq(secret_resp.status, 201, msg=secret_resp.body)
    let secret_id = field_string(
      rj_object(as_object(parse_json(secret_resp.body)), "secret"),
      "id",
    )
    let deleted_secret = request_ok(
      port,
      "DELETE",
      "/api/secrets/" + secret_id,
      token,
      None,
      None,
    )
    assert_eq(deleted_secret.status, 204, msg=deleted_secret.body)
    // Unknown secret ids are audited false with `{id}` too.
    let missing_secret_id = "sec_" + "0".repeat(24)
    let missing_secret = request_ok(
      port,
      "DELETE",
      "/api/secrets/" + missing_secret_id,
      token,
      None,
      None,
    )
    assert_eq(missing_secret.status, 404, msg=missing_secret.body)

    // Session-scoped provider override: the session id stays the audit target and detail
    // names the provider (or null when clearing). Create p2 for the override.
    let p2 = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p2\",\"base_url\":\"https://p2.example/v1\"}",
    )
    assert_eq(p2.status, 201, msg=p2.body)
    let override_set = reg_json(
      port, "PUT", "/api/sessions/sess-audit/provider", token, "{\"provider\":\"p2\"}",
    )
    assert_eq(override_set.status, 200, msg=override_set.body)
    let override_clear = reg_json(
      port, "PUT", "/api/sessions/sess-audit/provider", token, "{\"provider\":null}",
    )
    assert_eq(override_clear.status, 200, msg=override_clear.body)

    // MCP server create/update/delete; the inline credential is write-only.
    let mcp_created = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      "{\"name\":\"m1\",\"url\":\"http://127.0.0.1:9876/mcp\",\"auth_header\":\"Authorization\",\"credential\":{\"label\":\"m1 token\",\"value\":\"" +
      mcp_secret +
      "\"}}",
    )
    assert_eq(mcp_created.status, 201, msg=mcp_created.body)
    let mcp_updated = reg_json(
      port, "PUT", "/api/mcp-servers/m1", token, "{\"enabled\":false}",
    )
    assert_eq(mcp_updated.status, 200, msg=mcp_updated.body)
    let mcp_deleted = request_ok(
      port,
      "DELETE",
      "/api/mcp-servers/m1",
      token,
      None,
      None,
    )
    assert_eq(mcp_deleted.status, 204, msg=mcp_deleted.body)

    // Skill delete (seed a row + directory; Git import itself is covered elsewhere).
    let commit = "a".repeat(40)
    let skill_row : @db.SkillRow = {
      name: "alpha",
      description: "Alpha skill",
      source: "git",
      source_url: "https://example.com/skills.git",
      source_ref: Some("main"),
      commit,
      manifest_sha256: "manifest-sha",
      enabled: true,
      created_at: 10L,
      updated_at: 10L,
    }
    match @db.upsert_skill(home, skill_row) {
      Ok(_) => ()
      Err(error) => abort("seed skill: " + error)
    }
    @fs.mkdir(home + "/skills/alpha", recursive=true, allow_existing=true)
    @fs.write_text(home + "/skills/alpha/SKILL.md", "# alpha\n")
    let skill_deleted = request_ok(
      port,
      "DELETE",
      "/api/skills/alpha",
      token,
      None,
      None,
    )
    assert_eq(skill_deleted.status, 204, msg=skill_deleted.body)

    // Toolhost lifecycle in external mode: start, stop, restart.
    for action in ["start", "stop", "restart"] {
      let resp = request_ok(
        port,
        "POST",
        "/api/toolhost/" + action,
        token,
        None,
        None,
      )
      assert_eq(resp.status, 200, msg=action + ": " + resp.body)
    }

    // Read API rows carry the target detail.
    let audit_resp = request_ok(
      port,
      "GET",
      "/api/audit?limit=500",
      token,
      None,
      None,
    )
    assert_eq(audit_resp.status, 200)
    let events = audit_events(audit_resp)
    let provider_create = audit_event_named(events, "provider_create", "p1")
    assert_eq(field_string(audit_detail_of(provider_create), "name"), "p1")
    let mut p1_update_manual = false
    let mut p1_update_default = false
    for event in events {
      if field_string(event, "action") == "provider_update" &&
        field_string(event, "session") == "" {
        let detail = audit_detail_of(event)
        if field_string(detail, "name") == "p1" {
          match detail.get("source") {
            Some(@json.Json::String(value)) =>
              if value == "default" {
                p1_update_default = true
              }
            _ => p1_update_manual = true
          }
        }
      }
    }
    assert_true(
      p1_update_manual,
      msg="a manual provider PUT has no source discriminator",
    )
    assert_true(
      p1_update_default,
      msg="POST /provider/default is marked source=default",
    )
    assert_eq(
      field_string(
        audit_detail_of(audit_event_named(events, "provider_delete", "p1")),
        "name",
      ),
      "p1",
    )
    // Session-scoped override rows: session target + provider (or null) in detail; the
    // newest-first order puts the clear first.
    let override_events : Array[Map[String, @json.Json]] = []
    for event in events {
      if field_string(event, "action") == "provider_update" &&
        field_string(event, "session") == "sess-audit" {
        override_events.push(event)
      }
    }
    assert_eq(override_events.length(), 2)
    assert_eq(field_string(override_events[0], "action"), "provider_update")
    assert_true(field_bool(override_events[0], "ok"))
    let cleared_provider = match
      audit_detail_of(override_events[0]).get("provider") {
      Some(@json.Json::Null) => true
      _ => false
    }
    assert_true(cleared_provider)
    assert_eq(
      field_string(audit_detail_of(override_events[1]), "provider"),
      "p2",
    )
    assert_eq(
      field_string(
        audit_detail_of(audit_event_named(events, "mcp_server_create", "m1")),
        "name",
      ),
      "m1",
    )
    let mcp_manual = audit_event_named(events, "mcp_server_update", "m1")
    assert_eq(field_string(audit_detail_of(mcp_manual), "source"), "api")
    assert_eq(
      field_string(
        audit_detail_of(audit_event_named(events, "mcp_server_delete", "m1")),
        "name",
      ),
      "m1",
    )
    assert_eq(
      field_string(
        audit_detail_of(audit_event_named(events, "skill_delete", "alpha")),
        "name",
      ),
      "alpha",
    )

    // Secrets: id + kind + label, never the value.
    let standalone_set = audit_event_secret(
      events, "secret_set", "standalone-audit",
    )
    let standalone_detail = audit_detail_of(standalone_set)
    assert_eq(field_string(standalone_detail, "id"), secret_id)
    assert_eq(field_string(standalone_detail, "kind"), "api_key")
    assert_eq(field_string(standalone_detail, "label"), "standalone-audit")
    assert_eq(standalone_detail.get("value"), None)
    let standalone_delete = audit_event_secret(
      events, "secret_delete", "standalone-audit",
    )
    assert_eq(field_string(audit_detail_of(standalone_delete), "id"), secret_id)
    // The unknown-id delete is audited false with its id (no metadata row exists).
    let mut missing_delete_ok : Bool? = None
    for event in events {
      if field_string(event, "action") == "secret_delete" &&
        field_string(audit_detail_of(event), "id") == missing_secret_id {
        missing_delete_ok = Some(field_bool(event, "ok"))
      }
    }
    assert_eq(missing_delete_ok, Some(false))
    // Inline credentials also produce secret_set rows with id/kind/label.
    let inline_set = audit_event_secret(events, "secret_set", "p1 key")
    let inline_detail = audit_detail_of(inline_set)
    assert_eq(field_string(inline_detail, "kind"), "provider")
    assert_true(field_string(inline_detail, "id").has_prefix("sec_"))
    assert_eq(inline_detail.get("value"), None)

    // Toolhost detail: action + mode + status for every call.
    for action in ["start", "stop", "restart"] {
      let event = audit_event_action(events, "toolhost_" + action)
      let detail = audit_detail_of(event)
      assert_eq(field_string(detail, "action"), action)
      assert_eq(field_string(detail, "mode"), "external")
      assert_eq(field_string(detail, "status"), "external")
    }

    // No secret value appears anywhere in the read API response or in audit rows.
    for
      sentinel in [
        provider_secret, rotated_secret, standalone_secret, mcp_secret,
      ] {
      assert_true(
        !audit_resp.body.contains(sentinel),
        msg="a secret value leaked into the audit read API",
      )
    }
    let rows = registry_audit(home)
    for row in rows {
      assert_true(
        !row.detail.contains("sentinel"),
        msg="a secret value leaked into console_audit.detail: " + row.detail,
      )
    }
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "audit API: inline credential store failure audits secret_set and owner false" {
  let home = new_home("limes-console-audit-inline-fail")
  let blocking = home + ".secrets-file"
  @fs.write_text(blocking, "not a directory") catch {
    error => abort("write blocking file: " + error.to_string())
  }
  let config = registry_config(home, [("LIMES_CONSOLE_SECRETS_DIR", blocking)])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let sentinel = "sk-inline-failure-sentinel-5d9e"
    let resp = reg_json(
      port,
      "POST",
      "/api/providers",
      token,
      "{\"name\":\"p-fail\",\"base_url\":\"https://fail.example/v1\",\"credential\":{\"label\":\"fail key\",\"value\":\"" +
      sentinel +
      "\"}}",
    )
    assert_eq(resp.status, 500, msg=resp.body)
    let audit_resp = request_ok(
      port,
      "GET",
      "/api/audit?limit=500",
      token,
      None,
      None,
    )
    assert_eq(audit_resp.status, 200)
    let events = audit_events(audit_resp)
    let mut secret_failure : Map[String, @json.Json]? = None
    let mut provider_failure : Map[String, @json.Json]? = None
    for event in events {
      if field_string(event, "action") == "secret_set" {
        let detail = audit_detail_of(event)
        if field_string(detail, "label") == "fail key" {
          secret_failure = Some(event)
        }
      }
      if field_string(event, "action") == "provider_create" {
        let detail = audit_detail_of(event)
        if field_string(detail, "name") == "p-fail" {
          provider_failure = Some(event)
        }
      }
    }
    let sf = secret_failure.unwrap()
    assert_eq(field_bool(sf, "ok"), false)
    let sd = audit_detail_of(sf)
    assert_eq(field_string(sd, "kind"), "provider")
    assert_eq(field_string(sd, "label"), "fail key")
    assert_eq(sd.get("value"), None)
    let pf = provider_failure.unwrap()
    assert_eq(field_bool(pf, "ok"), false)
    assert_eq(field_string(audit_detail_of(pf), "name"), "p-fail")
    // The failed inline value appears nowhere in the audit API response.
    assert_true(!audit_resp.body.contains(sentinel))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
  @fs.remove(blocking, recursive=true, allow_missing=true)
}

///|
/// Minimal in-process MCP server answering the discovery probe: `initialize` returns a
/// protocol version, `notifications/initialized` is accepted, and `tools/list` returns the
/// supplied tool names. It lets a server test compare manual-update and discovery audit
/// detail without an external process.
async fn with_mock_mcp_server(
  tool_names : Array[String],
  f : async (UInt16) -> Unit,
) -> Unit {
  let tools : Array[@json.Json] = []
  for name in tool_names {
    tools.push(
      @json.Json::object({
        "name": @json.Json::string(name),
        "description": @json.Json::string("mock tool"),
        "inputSchema": @json.Json::object({
          "type": @json.Json::string("object"),
        }),
      }),
    )
  }
  let init_result = @json.Json::object({
    "jsonrpc": @json.Json::string("2.0"),
    "id": @json.Json::string("mock-init"),
    "result": @json.Json::object({
      "protocolVersion": @json.Json::string("2025-06-18"),
      "capabilities": @json.Json::object(Map([])),
      "serverInfo": @json.Json::object({
        "name": @json.Json::string("mock-mcp"),
        "version": @json.Json::string("0.1.0"),
      }),
    }),
  })
  let list_result = @json.Json::object({
    "jsonrpc": @json.Json::string("2.0"),
    "id": @json.Json::string("mock-list"),
    "result": @json.Json::object({ "tools": @json.Json::array(tools) }),
  })
  let app = @moonback.App(ctx => {
    ctx.add_middleware(
      @moonback.Middleware(next => {
        (req, res) => {
          let _ = next
          let text = match read_body_limited(req, 1024 * 1024) {
            Ok(bytes) => @utf8.decode_lossy(bytes)
            Err(_) => ""
          }
          let body = if text.contains("\"method\":\"initialize\"") {
            init_result
          } else if text.contains("\"method\":\"tools/list\"") {
            list_result
          } else {
            @json.Json::object(Map([]))
          }
          send_json_value(req, res, 200, body)
        }
      }),
    )
  })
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
async test "audit API: MCP discovery update detail differs from manual update and reports tools" {
  let home = new_home("limes-console-audit-discovery")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    with_mock_mcp_server(["echo_tool", "beta_tool"], mock_port => {
      let url = "http://127.0.0.1:" + mock_port.to_string() + "/mcp"
      let created = reg_json(
        port,
        "POST",
        "/api/mcp-servers",
        token,
        "{\"name\":\"m1\",\"url\":\"" + url + "\",\"auth_header\":\"\"}",
      )
      assert_eq(created.status, 201, msg=created.body)
      // Manual update -> {"name":"m1","source":"api"}.
      let updated = reg_json(
        port, "PUT", "/api/mcp-servers/m1", token, "{\"enabled\":true}",
      )
      assert_eq(updated.status, 200, msg=updated.body)
      // Discovery -> {"name":"m1","source":"discover","tools":2}.
      let discovered = request_ok(
        port,
        "POST",
        "/api/mcp-servers/m1/discover",
        token,
        None,
        None,
      )
      assert_eq(discovered.status, 200, msg=discovered.body)
      let discovered_obj = as_object(parse_json(discovered.body))
      assert_eq(field_int(discovered_obj, "discovered"), 2)
      // A failed discovery (closed port) records source=discover without a tools count.
      let bad_created = reg_json(
        port, "POST", "/api/mcp-servers", token, "{\"name\":\"bad\",\"url\":\"http://127.0.0.1:1/mcp\",\"auth_header\":\"\"}",
      )
      assert_eq(bad_created.status, 201, msg=bad_created.body)
      let failed = request_ok(
        port,
        "POST",
        "/api/mcp-servers/bad/discover",
        token,
        None,
        None,
      )
      assert_eq(failed.status, 502, msg=failed.body)
      // Unknown server 404 is a discovery failure too: audited false with the target name and
      // source=discover (same rule as the other discovery failures).
      let missing = request_ok(
        port,
        "POST",
        "/api/mcp-servers/ghost/discover",
        token,
        None,
        None,
      )
      assert_eq(missing.status, 404, msg=missing.body)

      let audit_resp = request_ok(
        port,
        "GET",
        "/api/audit?limit=500",
        token,
        None,
        None,
      )
      let events = audit_events(audit_resp)
      // Newest first: the discover row is newer than the manual update.
      let mut manual_event : Map[String, @json.Json]? = None
      let mut discovered_event : Map[String, @json.Json]? = None
      let mut failed_event : Map[String, @json.Json]? = None
      let mut missing_event : Map[String, @json.Json]? = None
      for event in events {
        if field_string(event, "action") == "mcp_server_update" {
          let detail = audit_detail_of(event)
          if field_string(detail, "name") == "m1" {
            if field_string(detail, "source") == "api" {
              manual_event = Some(event)
            } else if field_string(detail, "source") == "discover" {
              discovered_event = Some(event)
            }
          }
          if field_string(detail, "name") == "bad" {
            failed_event = Some(event)
          }
          if field_string(detail, "name") == "ghost" {
            missing_event = Some(event)
          }
        }
      }
      let manual_detail = audit_detail_of(manual_event.unwrap())
      assert_eq(field_string(manual_detail, "name"), "m1")
      assert_eq(field_string(manual_detail, "source"), "api")
      assert_eq(manual_detail.get("tools"), None)
      let discovered_detail = audit_detail_of(discovered_event.unwrap())
      assert_eq(field_string(discovered_detail, "name"), "m1")
      assert_eq(field_string(discovered_detail, "source"), "discover")
      assert_eq(field_int(discovered_detail, "tools"), 2)
      assert_eq(field_bool(discovered_event.unwrap(), "ok"), true)
      let failed_detail = audit_detail_of(failed_event.unwrap())
      assert_eq(field_string(failed_detail, "name"), "bad")
      assert_eq(field_string(failed_detail, "source"), "discover")
      assert_eq(failed_detail.get("tools"), None)
      assert_eq(field_bool(failed_event.unwrap(), "ok"), false)
      let missing_detail = audit_detail_of(missing_event.unwrap())
      assert_eq(field_string(missing_detail, "name"), "ghost")
      assert_eq(field_string(missing_detail, "source"), "discover")
      assert_eq(missing_detail.get("tools"), None)
      assert_eq(field_bool(missing_event.unwrap(), "ok"), false)
    })
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
