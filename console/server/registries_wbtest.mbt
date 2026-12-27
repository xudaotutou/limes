///|
/// Person registry API tests (ADR 0035): `/api/providers`, `/api/mcp-servers`,
/// `/api/secrets`, `/api/skills`, `/api/toolhost`, the per-session provider override and
/// the internal lease endpoints backed by `console.db`. Covers auth-before-404/405, the
/// locked JSON shapes, validation/refusal paths, write-only credentials, the secret store
/// files, catalog/tool derivation and the 13 new audit actions.

///|
const REG_SERVICE_TOKEN : String = "registry-service-token"

///|
fn registry_config(
  home : String,
  extra : Array[(String, String)],
) -> @core.Config {
  let vars : Map[String, String] = Map([])
  for pair in extra {
    vars[pair.0] = pair.1
  }
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_MCP_INTERNAL_TOKEN" => Some(REG_SERVICE_TOKEN)
      "LIMES_CONSOLE_SECRETS_DIR" =>
        match vars.get(name) {
          Some(value) => Some(value)
          None => Some(home + "/secrets")
        }
      _ => vars.get(name)
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn registry_audit(home : String) -> Array[@db.AuditRow] raise {
  let db = match @db.open_control_db(home) {
    Ok(db) => db
    Err(error) => fail("open db: " + error)
  }
  let rows = match db.list_audit() {
    Ok(rows) => rows
    Err(error) => {
      db.close()
      fail("list audit: " + error)
    }
  }
  db.close()
  rows
}

///|
fn registry_audit_actions(
  rows : Array[@db.AuditRow],
  action : String,
) -> Array[@db.AuditRow] {
  let out : Array[@db.AuditRow] = []
  for row in rows {
    if row.action == action {
      out.push(row)
    }
  }
  out
}

///|
fn rj_array(
  fields : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] {
  match fields.get(key) {
    Some(@json.Json::Array(items)) => items
    _ => abort("expected array field " + key)
  }
}

///|
fn rj_object(
  fields : Map[String, @json.Json],
  key : String,
) -> Map[String, @json.Json] {
  match fields.get(key) {
    Some(@json.Json::Object(value)) => value
    _ => abort("expected object field " + key)
  }
}

///|
async fn reg_json(
  port : UInt16,
  verb : String,
  path : String,
  token : String?,
  body : String,
) -> Resp {
  request_ok(port, verb, path, token, Some("application/json"), Some(body))
}

///|
#cfg(not(platform="windows"))
fn reg_server_body(
  name : String,
  url : String,
  auth_header : String,
  artifact : String,
  sessions : String,
) -> String {
  "{\"name\":\"" +
  name +
  "\",\"url\":\"" +
  url +
  "\",\"auth_header\":\"" +
  auth_header +
  "\",\"tools\":[{\"name\":\"hello_tool\",\"description\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}],\"artifact\":" +
  artifact +
  ",\"sessions\":" +
  sessions +
  "}"
}

///|
#cfg(not(platform="windows"))
fn reg_artifact_json(name : String, visibility : String) -> String {
  let source = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  let wasm = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
  "{\"name\":\"" +
  name +
  "\",\"version\":\"0.1.0\",\"description\":\"a test artifact\",\"runtime\":\"moonrun-v1\",\"inputSchema\":{\"type\":\"object\"},\"permissions\":{},\"sourceSha256\":\"" +
  source +
  "\",\"wasmSha256\":\"" +
  wasm +
  "\",\"visibility\":\"" +
  visibility +
  "\"}"
}

///|
#cfg(not(platform="windows"))
async test "providers API: CRUD, default, session override, write-only credential, audit and leases" {
  let home = new_home("limes-console-reg-providers")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Auth before 404/405: no bearer token on any provider route is 401.
    for
      pair in [
        ("GET", "/api/providers"),
        ("POST", "/api/providers"),
        ("PUT", "/api/providers/p1"),
        ("DELETE", "/api/providers/p1"),
        ("POST", "/api/providers/p1/default"),
        ("PUT", "/api/sessions/sess-1/provider"),
      ] {
      let unauth = request_ok(port, pair.0, pair.1, None, None, None)
      assert_eq(unauth.status, 401, msg=pair.0 + " " + pair.1)
    }
    let wrong_method = request_ok(
      port,
      "POST",
      "/api/providers/p1",
      token,
      None,
      None,
    )
    assert_eq(wrong_method.status, 405)
    assert_eq(header_of(wrong_method, "allow"), "PUT,DELETE")
    let missing = request_ok(
      port,
      "GET",
      "/api/providers/p1",
      token,
      None,
      None,
    )
    assert_eq(missing.status, 405)
    assert_eq(header_of(missing, "allow"), "PUT,DELETE")

    // Empty registry.
    let empty = request_ok(port, "GET", "/api/providers", token, None, None)
    assert_eq(empty.status, 200)
    let empty_obj = as_object(parse_json(empty.body))
    assert_eq(rj_array(empty_obj, "providers").length(), 0)
    assert_eq(field_is_null(empty_obj, "default"), true)

    // Validation failures are 400 and unaudited.
    let no_name = reg_json(
      port, "POST", "/api/providers", token, "{\"base_url\":\"https://p1.example/v1\"}",
    )
    assert_eq(no_name.status, 400)
    let bad_name = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"bad name\",\"base_url\":\"https://p1.example/v1\"}",
    )
    assert_eq(bad_name.status, 400)
    let bad_url = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p1\",\"base_url\":\"ftp://p1.example/v1\"}",
    )
    assert_eq(bad_url.status, 400)
    let bad_style = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\",\"style\":\"bogus\"}",
    )
    assert_eq(bad_style.status, 400)
    let both_credentials = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\",\"credential\":{\"value\":\"sk-x\"},\"credential_ref\":\"sec_000000000000000000000001\"}",
    )
    assert_eq(both_credentials.status, 400)
    assert_eq(registry_audit(home).length(), 0)

    // Create p1 with an inline write-only credential; it becomes the default automatically.
    let created = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\",\"style\":\"openai\",\"api_tags\":[\"fast\",\"vision\"],\"anthropic_version\":\"2023-06-01\",\"credential\":{\"label\":\"p1 key\",\"value\":\"sk-secret-one\"}}",
    )
    assert_eq(created.status, 201, msg=created.body)
    assert_true(
      !created.body.contains("sk-secret-one") &&
      !created.body.contains("credential_ref"),
      msg="a provider response must never carry the secret value or ref",
    )
    let p1 = rj_object(as_object(parse_json(created.body)), "provider")
    assert_eq(field_string(p1, "name"), "p1")
    assert_eq(field_string(p1, "base_url"), "https://p1.example/v1")
    assert_eq(field_string(p1, "style"), "openai")
    assert_eq(field_string(p1, "anthropic_version"), "2023-06-01")
    assert_eq(field_bool(p1, "has_credential"), true)
    assert_eq(field_bool(p1, "is_default"), true)
    assert_eq(field_bool(p1, "enabled"), true)
    assert_eq(rj_array(p1, "api_tags").length(), 2)
    // The inline credential became a secret row and a 0600 file in the secret store.
    let secrets_resp = request_ok(
      port,
      "GET",
      "/api/secrets",
      token,
      None,
      None,
    )
    let secrets = rj_array(as_object(parse_json(secrets_resp.body)), "secrets")
    assert_eq(secrets.length(), 1)
    let secret0 = as_object(secrets[0])
    let secret_id = field_string(secret0, "id")
    assert_true(secret_id.has_prefix("sec_") && secret_id.length() == 28)
    assert_eq(field_string(secret0, "kind"), "provider")
    assert_eq(field_string(secret0, "label"), "p1 key")
    assert_eq(
      field_string(secret0, "fingerprint"),
      @launcher.sha256_hex(@utf8.encode("sk-secret-one")),
    )
    assert_true(!secrets_resp.body.contains("sk-secret-one"))
    assert_eq(
      read_text_or_empty(home + "/secrets/" + secret_id),
      "sk-secret-one",
    )

    // Second provider is not default; a duplicate name is refused (409, audited false).
    let p2_created = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p2\",\"base_url\":\"https://p2.example/v1\"}",
    )
    assert_eq(p2_created.status, 201, msg=p2_created.body)
    let p2 = rj_object(as_object(parse_json(p2_created.body)), "provider")
    assert_eq(field_bool(p2, "is_default"), false)
    assert_eq(field_bool(p2, "has_credential"), false)
    let duplicate = reg_json(
      port, "POST", "/api/providers", token, "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\"}",
    )
    assert_eq(duplicate.status, 409)
    let list = request_ok(port, "GET", "/api/providers", token, None, None)
    let list_obj = as_object(parse_json(list.body))
    assert_eq(rj_array(list_obj, "providers").length(), 2)
    assert_eq(field_string(list_obj, "default"), "p1")

    // PUT keeps the credential when omitted, rotates on a new value and clears on null.
    let updated = reg_json(
      port, "PUT", "/api/providers/p1", token, "{\"base_url\":\"https://p1.example/v2\",\"style\":\"anthropic\"}",
    )
    assert_eq(updated.status, 200, msg=updated.body)
    let p1_after = rj_object(as_object(parse_json(updated.body)), "provider")
    assert_eq(field_string(p1_after, "base_url"), "https://p1.example/v2")
    assert_eq(field_string(p1_after, "style"), "anthropic")
    assert_eq(field_bool(p1_after, "has_credential"), true)
    assert_eq(field_string(p1_after, "anthropic_version"), "2023-06-01")
    let rotated = reg_json(
      port, "PUT", "/api/providers/p1", token, "{\"base_url\":\"https://p1.example/v2\",\"credential\":{\"value\":\"sk-secret-two\"}}",
    )
    assert_eq(rotated.status, 200, msg=rotated.body)
    let secrets_after = rj_array(
      as_object(
        parse_json(
          request_ok(port, "GET", "/api/secrets", token, None, None).body,
        ),
      ),
      "secrets",
    )
    assert_eq(secrets_after.length(), 2)
    let cleared = reg_json(
      port, "PUT", "/api/providers/p1", token, "{\"base_url\":\"https://p1.example/v2\",\"credential\":null}",
    )
    assert_eq(cleared.status, 200, msg=cleared.body)
    assert_eq(
      field_bool(
        rj_object(as_object(parse_json(cleared.body)), "provider"),
        "has_credential",
      ),
      false,
    )
    // The old secrets stay until the person deletes them (none are referenced now).
    // Reference an existing secret by id on p2; an unknown ref is refused.
    let bad_ref = reg_json(
      port, "PUT", "/api/providers/p2", token, "{\"base_url\":\"https://p2.example/v1\",\"credential_ref\":\"sec_000000000000000000000009\"}",
    )
    assert_eq(bad_ref.status, 400)
    let ref_ok = reg_json(
      port,
      "PUT",
      "/api/providers/p2",
      token,
      "{\"base_url\":\"https://p2.example/v1\",\"credential_ref\":\"" +
      secret_id +
      "\"}",
    )
    assert_eq(ref_ok.status, 200, msg=ref_ok.body)
    assert_eq(
      field_bool(
        rj_object(as_object(parse_json(ref_ok.body)), "provider"),
        "has_credential",
      ),
      true,
    )
    // A referenced secret cannot be deleted.
    let secret_delete = request_ok(
      port,
      "DELETE",
      "/api/secrets/" + secret_id,
      token,
      None,
      None,
    )
    assert_eq(secret_delete.status, 409, msg=secret_delete.body)
    // Updating a missing provider is 404.
    let missing_put = reg_json(
      port, "PUT", "/api/providers/nope", token, "{\"base_url\":\"https://nope.example/v1\"}",
    )
    assert_eq(missing_put.status, 404)

    // Default + per-session override.
    let made_default = request_ok(
      port,
      "POST",
      "/api/providers/p2/default",
      token,
      None,
      None,
    )
    assert_eq(made_default.status, 200, msg=made_default.body)
    let made_obj = as_object(parse_json(made_default.body))
    assert_eq(field_string(made_obj, "default"), "p2")
    let default_missing = request_ok(
      port,
      "POST",
      "/api/providers/nope/default",
      token,
      None,
      None,
    )
    assert_eq(default_missing.status, 404)
    let override_none = reg_json(
      port, "GET", "/api/sessions/sess-1/provider", token, "",
    )
    assert_eq(override_none.status, 200, msg=override_none.body)
    let override_none_obj = as_object(parse_json(override_none.body))
    assert_eq(field_string(override_none_obj, "session"), "sess-1")
    assert_eq(field_is_null(override_none_obj, "provider"), true)
    let override = reg_json(
      port, "PUT", "/api/sessions/sess-1/provider", token, "{\"provider\":\"p1\"}",
    )
    assert_eq(override.status, 200, msg=override.body)
    let override_obj = as_object(parse_json(override.body))
    assert_eq(field_string(override_obj, "session"), "sess-1")
    assert_eq(field_string(override_obj, "provider"), "p1")
    let override_get = reg_json(
      port, "GET", "/api/sessions/sess-1/provider", token, "",
    )
    assert_eq(override_get.status, 200, msg=override_get.body)
    assert_eq(
      field_string(as_object(parse_json(override_get.body)), "provider"),
      "p1",
    )
    let override_bad = reg_json(
      port, "PUT", "/api/sessions/sess-1/provider", token, "{\"provider\":\"nope\"}",
    )
    assert_eq(override_bad.status, 404)
    // Internal provider lease: the session override wins over the default; p1 has no
    // credential right now, so the lease fails closed with 403.
    let lease_no_cred = reg_json(
      port,
      "POST",
      "/internal/provider/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"sess-1\"}",
    )
    assert_eq(lease_no_cred.status, 403, msg=lease_no_cred.body)
    assert_true(lease_no_cred.body.contains("has no credential configured"))
    // Give p1 a credential again; the lease returns the secret value only on the internal
    // endpoint.
    let _ = reg_json(
      port, "PUT", "/api/providers/p1", token, "{\"base_url\":\"https://p1.example/v2\",\"credential\":{\"value\":\"sk-lease-value\"}}",
    )
    let lease = reg_json(
      port,
      "POST",
      "/internal/provider/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"sess-1\"}",
    )
    assert_eq(lease.status, 200, msg=lease.body)
    let lease_obj = as_object(parse_json(lease.body))
    assert_eq(field_string(lease_obj, "name"), "p1")
    assert_eq(field_string(lease_obj, "base_url"), "https://p1.example/v2")
    assert_eq(field_string(lease_obj, "style"), "anthropic")
    assert_eq(field_string(lease_obj, "api_key"), "sk-lease-value")
    // A session without an override leases the default (p2).
    let lease_default = reg_json(
      port,
      "POST",
      "/internal/provider/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"sess-2\"}",
    )
    assert_eq(lease_default.status, 200, msg=lease_default.body)
    assert_eq(
      field_string(as_object(parse_json(lease_default.body)), "name"),
      "p2",
    )
    let lease_unauth = reg_json(
      port,
      "POST",
      "/internal/provider/lease",
      None,
      "{\"session_id\":\"sess-2\"}",
    )
    assert_eq(lease_unauth.status, 401)

    // Deleting the default reassigns it to the first remaining enabled provider (p1).
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/providers/p2",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    let after_delete = as_object(
      parse_json(
        request_ok(port, "GET", "/api/providers", token, None, None).body,
      ),
    )
    assert_eq(field_string(after_delete, "default"), "p1")
    assert_eq(rj_array(after_delete, "providers").length(), 1)
    let delete_again = request_ok(
      port,
      "DELETE",
      "/api/providers/p2",
      token,
      None,
      None,
    )
    assert_eq(delete_again.status, 404)

    // Audit: session column "" for provider actions, the session id for the override.
    let audits = registry_audit(home)
    let creates = registry_audit_actions(audits, "provider_create")
    assert_eq(creates.length(), 3)
    assert_eq(creates[0].user, "person")
    assert_eq(creates[0].session, "")
    assert_eq(creates[0].ok, true)
    assert_eq(creates[1].ok, true)
    assert_eq(creates[2].ok, false)
    let updates = registry_audit_actions(audits, "provider_update")
    assert_true(updates.length() >= 6)
    let mut override_audits = 0
    for row in updates {
      if row.session == "sess-1" && row.ok {
        override_audits += 1
      }
    }
    assert_eq(override_audits, 1)
    let deletes = registry_audit_actions(audits, "provider_delete")
    assert_eq(deletes.length(), 2)
    assert_eq(deletes[0].ok, true)
    assert_eq(deletes[1].ok, false)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "secrets API: metadata only, write to the secret store, 409 while referenced" {
  let home = new_home("limes-console-reg-secrets")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let unauth = request_ok(port, "GET", "/api/secrets", None, None, None)
    assert_eq(unauth.status, 401)
    let empty = request_ok(port, "GET", "/api/secrets", token, None, None)
    assert_eq(empty.status, 200)
    assert_eq(
      rj_array(as_object(parse_json(empty.body)), "secrets").length(),
      0,
    )
    // Validation.
    assert_eq(
      reg_json(
        port, "POST", "/api/secrets", token, "{\"kind\":\"\",\"label\":\"x\",\"value\":\"v\"}",
      ).status,
      400,
    )
    assert_eq(
      reg_json(
        port, "POST", "/api/secrets", token, "{\"kind\":\"api_key\",\"label\":\"x\",\"value\":\"\"}",
      ).status,
      400,
    )
    assert_eq(
      reg_json(
        port, "POST", "/api/secrets", token, "{\"kind\":\"api_key\",\"label\":\"x\"}",
      ).status,
      400,
    )
    assert_eq(registry_audit(home).length(), 0)
    // Create: 201 metadata only, value in the secret store (0600).
    let created = reg_json(
      port, "POST", "/api/secrets", token, "{\"kind\":\"api_key\",\"label\":\"standalone\",\"value\":\"top-secret-value\"}",
    )
    assert_eq(created.status, 201, msg=created.body)
    assert_true(!created.body.contains("top-secret-value"))
    let meta = rj_object(as_object(parse_json(created.body)), "secret")
    let id = field_string(meta, "id")
    assert_true(id.has_prefix("sec_") && id.length() == 28)
    assert_eq(field_string(meta, "kind"), "api_key")
    assert_eq(field_string(meta, "label"), "standalone")
    assert_eq(
      field_string(meta, "fingerprint"),
      @launcher.sha256_hex(@utf8.encode("top-secret-value")),
    )
    assert_eq(read_text_or_empty(home + "/secrets/" + id), "top-secret-value")
    // Reference it from a provider; deletion is refused with 409 naming the owner.
    let provider = reg_json(
      port,
      "POST",
      "/api/providers",
      token,
      "{\"name\":\"p1\",\"base_url\":\"https://p1.example/v1\",\"credential_ref\":\"" +
      id +
      "\"}",
    )
    assert_eq(provider.status, 201, msg=provider.body)
    let refused = request_ok(
      port,
      "DELETE",
      "/api/secrets/" + id,
      token,
      None,
      None,
    )
    assert_eq(refused.status, 409, msg=refused.body)
    assert_true(refused.body.contains("provider:p1"), msg=refused.body)
    // A missing secret is 404; an invalid id is 404 too.
    assert_eq(
      request_ok(
        port,
        "DELETE",
        "/api/secrets/sec_000000000000000000000009",
        token,
        None,
        None,
      ).status,
      404,
    )
    assert_eq(
      request_ok(port, "DELETE", "/api/secrets/not-an-id", token, None, None).status,
      404,
    )
    // Unreference, then delete: 204 and the file is gone.
    let detached = reg_json(
      port, "PUT", "/api/providers/p1", token, "{\"base_url\":\"https://p1.example/v1\",\"credential_ref\":null}",
    )
    assert_eq(detached.status, 200, msg=detached.body)
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/secrets/" + id,
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    assert_eq(read_text_or_empty(home + "/secrets/" + id), "")
    assert_eq(
      rj_array(
        as_object(
          parse_json(
            request_ok(port, "GET", "/api/secrets", token, None, None).body,
          ),
        ),
        "secrets",
      ).length(),
      0,
    )
    let audits = registry_audit(home)
    let sets = registry_audit_actions(audits, "secret_set")
    assert_eq(sets.length(), 1)
    assert_eq(sets[0].user, "person")
    assert_eq(sets[0].session, "")
    assert_eq(sets[0].ok, true)
    let dels = registry_audit_actions(audits, "secret_delete")
    // 409 referenced, unknown-id 404, invalid-id 404 (all false), then the successful delete.
    assert_eq(dels.length(), 4)
    assert_eq(dels[0].ok, false)
    assert_eq(dels[1].ok, false)
    assert_eq(dels[2].ok, false)
    assert_eq(dels[3].ok, true)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "mcp-servers API: CRUD, allowlists, tools/artifact, catalogs, leases, validation and audit" {
  let home = new_home("limes-console-reg-mcp")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let unauth = request_ok(port, "GET", "/api/mcp-servers", None, None, None)
    assert_eq(unauth.status, 401)
    let get = request_ok(port, "GET", "/api/mcp-servers", token, None, None)
    assert_eq(get.status, 200)
    assert_eq(rj_array(as_object(parse_json(get.body)), "servers").length(), 0)

    // Validation and reserved names.
    let artifact = reg_artifact_json("hello_tool", "shared")
    let reserved_control = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      reg_server_body(
        "limes_control", "http://127.0.0.1:9876/mcp", "", artifact, "null",
      ),
    )
    assert_eq(reserved_control.status, 400)
    assert_true(
      reserved_control.body.contains("reserved"),
      msg=reserved_control.body,
    )
    let reserved_tool = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      reg_server_body(
        "limes_tool_demo", "http://127.0.0.1:9876/mcp", "", artifact, "null",
      ),
    )
    assert_eq(reserved_tool.status, 400)
    let bad_url = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m\",\"url\":\"ftp://x/mcp\"}",
    )
    assert_eq(bad_url.status, 400)
    let bad_tools = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m\",\"url\":\"http://127.0.0.1:9876/mcp\",\"tools\":\"nope\"}",
    )
    assert_eq(bad_tools.status, 400)
    let dup_tools = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m\",\"url\":\"http://127.0.0.1:9876/mcp\",\"tools\":[{\"name\":\"t\"},{\"name\":\"t\"}]}",
    )
    assert_eq(dup_tools.status, 400)
    let bad_artifact = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m\",\"url\":\"http://127.0.0.1:9876/mcp\",\"artifact\":{\"name\":\"Bad Name\",\"version\":\"1\",\"description\":\"\",\"runtime\":\"moonrun-v1\",\"sourceSha256\":\"x\",\"wasmSha256\":\"y\"}}",
    )
    assert_eq(bad_artifact.status, 400)
    let bad_session = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m\",\"url\":\"http://127.0.0.1:9876/mcp\",\"sessions\":[\"../escape\"]}",
    )
    assert_eq(bad_session.status, 400)
    assert_eq(registry_audit(home).length(), 0)

    // Create m1: tools: [], public (auth_header ""), shared artifact, allowlist session-b.
    let m1_resp = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      reg_server_body(
        "m1", "http://127.0.0.1:9877/mcp", "", artifact, "[\"session-b\"]",
      ),
    )
    assert_eq(m1_resp.status, 201, msg=m1_resp.body)
    let m1 = rj_object(as_object(parse_json(m1_resp.body)), "server")
    assert_eq(field_string(m1, "name"), "m1")
    assert_eq(field_string(m1, "auth_header"), "")
    assert_eq(field_bool(m1, "has_credential"), false)
    assert_eq(field_bool(m1, "enabled"), true)
    let m1_sessions = rj_array(m1, "sessions")
    assert_eq(m1_sessions.length(), 1)
    assert_eq(tools_string_at(m1_sessions, 0), "session-b")
    assert_eq(rj_array(m1, "tools").length(), 1)
    assert_eq(field_string(rj_object(m1, "artifact"), "name"), "hello_tool")
    let dup = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      reg_server_body("m1", "http://127.0.0.1:9877/mcp", "", artifact, "null"),
    )
    assert_eq(dup.status, 409)

    // Create m2: authenticated credential, tools: [] (allowed), no allowlist (all sessions).
    let m2_resp = reg_json(
      port, "POST", "/api/mcp-servers", token, "{\"name\":\"m2\",\"url\":\"http://127.0.0.1:9878/mcp\",\"credential\":{\"label\":\"m2 token\",\"value\":\"mcp-secret-one\"}}",
    )
    assert_eq(m2_resp.status, 201, msg=m2_resp.body)
    let m2 = rj_object(as_object(parse_json(m2_resp.body)), "server")
    assert_eq(field_bool(m2, "has_credential"), true)
    assert_eq(rj_array(m2, "tools").length(), 0)
    assert_eq(field_is_null(m2, "artifact"), true)
    assert_eq(field_is_null(m2, "sessions"), true)
    assert_true(!m2_resp.body.contains("mcp-secret-one"))
    let m2_secrets = rj_array(
      as_object(
        parse_json(
          request_ok(port, "GET", "/api/secrets", token, None, None).body,
        ),
      ),
      "secrets",
    )
    assert_eq(m2_secrets.length(), 1)
    let m2_secret_id = field_string(as_object(m2_secrets[0]), "id")
    assert_eq(
      read_text_or_empty(home + "/secrets/" + m2_secret_id),
      "mcp-secret-one",
    )

    // GET lists both, in creation order.
    let listed = as_object(
      parse_json(
        request_ok(port, "GET", "/api/mcp-servers", token, None, None).body,
      ),
    )
    let servers = rj_array(listed, "servers")
    assert_eq(servers.length(), 2)
    assert_eq(field_string(as_object(servers[0]), "name"), "m1")
    assert_eq(field_string(as_object(servers[1]), "name"), "m2")

    // /api/tools derives from the DB: m1's artifact with allowedSessions ["session-b"].
    let tools_resp = request_ok(port, "GET", "/api/tools", token, None, None)
    let tools = rj_array(as_object(parse_json(tools_resp.body)), "tools")
    assert_eq(tools.length(), 1)
    let tool = as_object(tools[0])
    assert_eq(field_string(tool, "name"), "hello_tool")
    assert_eq(field_string(tool, "server"), "m1")
    assert_eq(rj_array(tool, "allowedSessions").length(), 1)
    assert_eq(
      tools_string_at(rj_array(tool, "allowedSessions"), 0),
      "session-b",
    )
    assert_true(!tools_resp.body.contains("mcp-secret-one"))

    // Internal MCP lease/policy: allowlist and credential are enforced from the DB.
    let lease_ok = reg_json(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"session-b\",\"server\":\"m1\"}",
    )
    assert_eq(lease_ok.status, 200, msg=lease_ok.body)
    let lease_ok_obj = as_object(parse_json(lease_ok.body))
    assert_eq(field_string(lease_ok_obj, "value"), "")
    assert_eq(field_string(lease_ok_obj, "url"), "http://127.0.0.1:9877/mcp")
    let lease_denied = reg_json(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"session-a\",\"server\":\"m1\"}",
    )
    assert_eq(lease_denied.status, 403, msg=lease_denied.body)
    let m2_lease = reg_json(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"session-a\",\"server\":\"m2\"}",
    )
    assert_eq(m2_lease.status, 200, msg=m2_lease.body)
    assert_eq(
      field_string(as_object(parse_json(m2_lease.body)), "value"),
      "mcp-secret-one",
    )
    let policy_a = as_object(
      parse_json(
        reg_json(
          port,
          "POST",
          "/internal/mcp/policy",
          Some(REG_SERVICE_TOKEN),
          "{\"session_id\":\"session-a\"}",
        ).body,
      ),
    )
    assert_eq(rj_array(policy_a, "servers").length(), 1)
    assert_eq(
      field_string(as_object(rj_array(policy_a, "servers")[0]), "name"),
      "m2",
    )
    // m1 is allowlisted to session-b, so it appears in session-b's catalog but not in the
    // global (session "") catalog; m2 has no allowlist and appears in both.
    let global_catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(!global_catalog.contains("hello_tool"))
    assert_true(global_catalog.contains("m2"))
    let session_b_catalog = read_text_or_empty(
      home + "/mcp/catalogs/session-b.json",
    )
    assert_true(session_b_catalog.contains("hello_tool"))

    // PUT is partial: clearing the allowlist (null) makes m1 available to everyone; clearing
    // tools and rotating the credential work; unknown/mismatched names are refused.
    let clear_allow = reg_json(
      port, "PUT", "/api/mcp-servers/m1", token, "{\"sessions\":null}",
    )
    assert_eq(clear_allow.status, 200, msg=clear_allow.body)
    assert_eq(
      field_is_null(
        rj_object(as_object(parse_json(clear_allow.body)), "server"),
        "sessions",
      ),
      true,
    )
    let lease_after = reg_json(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"session-a\",\"server\":\"m1\"}",
    )
    assert_eq(lease_after.status, 200, msg=lease_after.body)
    assert_true(
      read_text_or_empty(home + "/mcp/catalog.json").contains("hello_tool"),
      msg="clearing the allowlist puts m1 back in the global catalog",
    )
    let mismatch = reg_json(
      port, "PUT", "/api/mcp-servers/m1", token, "{\"name\":\"other\",\"url\":\"http://127.0.0.1:9877/mcp\"}",
    )
    assert_eq(mismatch.status, 400)
    let missing_put = reg_json(
      port, "PUT", "/api/mcp-servers/nope", token, "{\"url\":\"http://127.0.0.1:9877/mcp\"}",
    )
    assert_eq(missing_put.status, 404)
    // Rotate m2's credential inline (old secret stays until deleted), then disable it.
    let rotate = reg_json(
      port, "PUT", "/api/mcp-servers/m2", token, "{\"credential\":{\"label\":\"m2 token\",\"value\":\"mcp-secret-two\"}}",
    )
    assert_eq(rotate.status, 200, msg=rotate.body)
    let disable = reg_json(
      port, "PUT", "/api/mcp-servers/m2", token, "{\"enabled\":false}",
    )
    assert_eq(disable.status, 200, msg=disable.body)
    assert_eq(
      field_bool(
        rj_object(as_object(parse_json(disable.body)), "server"),
        "enabled",
      ),
      false,
    )
    let disabled_lease = reg_json(
      port,
      "POST",
      "/internal/mcp/lease",
      Some(REG_SERVICE_TOKEN),
      "{\"session_id\":\"session-a\",\"server\":\"m2\"}",
    )
    assert_eq(disabled_lease.status, 403)
    // m1's artifact still lists in /api/tools; a disabled server's artifact does not.
    let tools2 = rj_array(
      as_object(
        parse_json(
          request_ok(port, "GET", "/api/tools", token, None, None).body,
        ),
      ),
      "tools",
    )
    assert_eq(tools2.length(), 1)
    // Delete m1: 204, then 404; /api/tools empties and the catalog is rewritten.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/mcp-servers/m1",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    let tools3 = rj_array(
      as_object(
        parse_json(
          request_ok(port, "GET", "/api/tools", token, None, None).body,
        ),
      ),
      "tools",
    )
    assert_eq(tools3.length(), 0)
    assert_true(
      !read_text_or_empty(home + "/mcp/catalog.json").contains("hello_tool"),
    )
    assert_eq(
      request_ok(port, "DELETE", "/api/mcp-servers/m1", token, None, None).status,
      404,
    )

    // Audit.
    let audits = registry_audit(home)
    let creates = registry_audit_actions(audits, "mcp_server_create")
    assert_eq(creates.length(), 3)
    assert_eq(creates[0].user, "person")
    assert_eq(creates[0].session, "")
    assert_eq(creates[0].ok, true)
    assert_eq(creates[1].ok, false)
    assert_eq(creates[2].ok, true)
    let updates = registry_audit_actions(audits, "mcp_server_update")
    assert_eq(updates.length(), 4)
    assert_eq(updates[0].ok, true)
    assert_eq(updates[1].ok, false)
    let deletes = registry_audit_actions(audits, "mcp_server_delete")
    assert_eq(deletes.length(), 2)
    assert_eq(deletes[0].ok, true)
    assert_eq(deletes[1].ok, false)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "toolhost API: external override is reported and lifecycle is audited" {
  let home = new_home("limes-console-reg-toolhost")
  let config = registry_config(home, [
    ("LIMES_TOOLHOST_URL", "http://127.0.0.1:19876"),
  ])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let unauth = request_ok(port, "GET", "/api/toolhost", None, None, None)
    assert_eq(unauth.status, 401)
    let got = request_ok(port, "GET", "/api/toolhost", token, None, None)
    assert_eq(got.status, 200, msg=got.body)
    let status = as_object(parse_json(got.body))
    assert_eq(field_string(status, "mode"), "external")
    assert_eq(field_string(status, "url"), "http://127.0.0.1:19876")
    assert_eq(field_string(status, "status"), "external")
    assert_eq(field_string(status, "image"), "limes-toolhost:dev")
    assert_true(field_int(status, "updated_at") > 0, msg="updated_at set")
    assert_true(status.get("detail") is Some(_))
    // start/stop/restart report the same external status and never touch a container.
    for
      pair in [
        ("/api/toolhost/start", "toolhost_start"),
        ("/api/toolhost/stop", "toolhost_stop"),
        ("/api/toolhost/restart", "toolhost_restart"),
      ] {
      let resp = request_ok(port, "POST", pair.0, token, None, None)
      assert_eq(resp.status, 200, msg=pair.0 + ": " + resp.body)
      let obj = as_object(parse_json(resp.body))
      assert_eq(field_string(obj, "mode"), "external", msg=pair.0)
      assert_eq(field_string(obj, "status"), "external", msg=pair.0)
      let audits = registry_audit_actions(registry_audit(home), pair.1)
      assert_eq(audits.length(), 1, msg=pair.1)
      assert_eq(audits[0].session, "")
      assert_eq(audits[0].ok, true)
    }
    let wrong_method = request_ok(
      port,
      "GET",
      "/api/toolhost/start",
      token,
      None,
      None,
    )
    assert_eq(wrong_method.status, 405)
    assert_eq(header_of(wrong_method, "allow"), "POST")
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "toolhost API: without a managed launcher the status is unsupported and start is soft" {
  let home = new_home("limes-console-reg-toolhost-unsupported")
  let config = registry_config(home, [("LIMES_LAUNCHER", "none")])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let got = request_ok(port, "GET", "/api/toolhost", token, None, None)
    assert_eq(got.status, 200, msg=got.body)
    let status = as_object(parse_json(got.body))
    assert_eq(field_string(status, "mode"), "managed")
    assert_eq(field_string(status, "url"), "http://limes-toolhost:19876")
    assert_eq(field_string(status, "status"), "unsupported")
    let start = request_ok(
      port,
      "POST",
      "/api/toolhost/start",
      token,
      None,
      None,
    )
    assert_eq(start.status, 200, msg=start.body)
    let start_obj = as_object(parse_json(start.body))
    assert_eq(field_string(start_obj, "status"), "unsupported")
    let audits = registry_audit_actions(registry_audit(home), "toolhost_start")
    assert_eq(audits.length(), 1)
    assert_eq(audits[0].ok, false)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "skills API: list/delete from the DB, import validation and audit" {
  let home = new_home("limes-console-reg-skills")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let unauth = request_ok(port, "GET", "/api/skills", None, None, None)
    assert_eq(unauth.status, 401)
    // Empty list.
    let empty = request_ok(port, "GET", "/api/skills", token, None, None)
    assert_eq(empty.status, 200)
    assert_eq(rj_array(as_object(parse_json(empty.body)), "skills").length(), 0)
    // Import validation: bad URL, bad ref, bad name -> 400 and unaudited.
    assert_eq(
      reg_json(
        port, "POST", "/api/skills/import", token, "{\"url\":\"ftp://x/repo.git\"}",
      ).status,
      400,
    )
    assert_eq(
      reg_json(
        port, "POST", "/api/skills/import", token, "{\"url\":\"https://example.com/r.git\",\"ref\":\"..\"}",
      ).status,
      400,
    )
    assert_eq(
      reg_json(
        port, "POST", "/api/skills/import", token, "{\"url\":\"https://example.com/r.git\",\"name\":\"Bad Name\"}",
      ).status,
      400,
    )
    assert_eq(registry_audit(home).length(), 0)
    // Seed a skill row + directory (the Git import itself is covered by launcher and shell
    // tests) and exercise GET/DELETE through the API.
    let commit = "a".repeat(40)
    let row : @db.SkillRow = {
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
    match @db.upsert_skill(home, row) {
      Ok(_) => ()
      Err(error) => fail("seed skill: " + error)
    }
    @fs.mkdir(home + "/skills/alpha", recursive=true, allow_existing=true)
    @fs.write_text(home + "/skills/alpha/SKILL.md", "# alpha\n")
    let listed = as_object(
      parse_json(request_ok(port, "GET", "/api/skills", token, None, None).body),
    )
    let skills = rj_array(listed, "skills")
    assert_eq(skills.length(), 1)
    let skill = as_object(skills[0])
    assert_eq(field_string(skill, "name"), "alpha")
    assert_eq(field_string(skill, "description"), "Alpha skill")
    assert_eq(field_string(skill, "source"), "git")
    assert_eq(
      field_string(skill, "source_url"),
      "https://example.com/skills.git",
    )
    assert_eq(field_string(skill, "source_ref"), "main")
    assert_eq(field_string(skill, "commit"), commit)
    assert_eq(field_string(skill, "manifest_sha256"), "manifest-sha")
    assert_eq(field_bool(skill, "enabled"), true)
    // PUT /api/skills/{name}: disable moves the directory to .disabled-alpha and reports the
    // new state; bad bodies are 400, unknown names 404 (audited false); enabling moves it back.
    let disabled = reg_json(
      port, "PUT", "/api/skills/alpha", token, "{\"enabled\":false}",
    )
    assert_eq(disabled.status, 200, msg=disabled.body)
    assert_eq(
      field_bool(
        rj_object(as_object(parse_json(disabled.body)), "skill"),
        "enabled",
      ),
      false,
    )
    assert_eq(read_text_or_empty(home + "/skills/alpha/SKILL.md"), "")
    assert_eq(
      read_text_or_empty(home + "/skills/.disabled-alpha/SKILL.md"),
      "# alpha\n",
    )
    let disabled_list = as_object(
      parse_json(request_ok(port, "GET", "/api/skills", token, None, None).body),
    )
    assert_eq(
      field_bool(as_object(rj_array(disabled_list, "skills")[0]), "enabled"),
      false,
    )
    assert_eq(
      reg_json(port, "PUT", "/api/skills/alpha", token, "{}").status,
      400,
    )
    assert_eq(
      reg_json(port, "PUT", "/api/skills/alpha", token, "{\"enabled\":\"no\"}").status,
      400,
    )
    assert_eq(
      reg_json(port, "PUT", "/api/skills/nope", token, "{\"enabled\":true}").status,
      404,
    )
    let enabled = reg_json(
      port, "PUT", "/api/skills/alpha", token, "{\"enabled\":true}",
    )
    assert_eq(enabled.status, 200, msg=enabled.body)
    assert_eq(
      field_bool(
        rj_object(as_object(parse_json(enabled.body)), "skill"),
        "enabled",
      ),
      true,
    )
    assert_eq(read_text_or_empty(home + "/skills/alpha/SKILL.md"), "# alpha\n")
    assert_eq(read_text_or_empty(home + "/skills/.disabled-alpha/SKILL.md"), "")
    // DELETE removes the row and directory; a second delete is 404.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/skills/alpha",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 204, msg=deleted.body)
    assert_eq(read_text_or_empty(home + "/skills/alpha/SKILL.md"), "")
    assert_eq(
      rj_array(
        as_object(
          parse_json(
            request_ok(port, "GET", "/api/skills", token, None, None).body,
          ),
        ),
        "skills",
      ).length(),
      0,
    )
    assert_eq(
      request_ok(port, "DELETE", "/api/skills/alpha", token, None, None).status,
      404,
    )
    // A skill whose name is literally `import` is not shadowed by POST /api/skills/import:
    // PUT/DELETE reach the detail handler for it.
    let import_row : @db.SkillRow = {
      name: "import",
      description: "Skill named import",
      source: "git",
      source_url: "https://example.com/skills.git",
      source_ref: Some("main"),
      commit,
      manifest_sha256: "manifest-sha",
      enabled: true,
      created_at: 11L,
      updated_at: 11L,
    }
    match @db.upsert_skill(home, import_row) {
      Ok(_) => ()
      Err(error) => fail("seed import skill: " + error)
    }
    @fs.mkdir(home + "/skills/import", recursive=true, allow_existing=true)
    @fs.write_text(home + "/skills/import/SKILL.md", "# import\n")
    let import_disabled = reg_json(
      port, "PUT", "/api/skills/import", token, "{\"enabled\":false}",
    )
    assert_eq(import_disabled.status, 200, msg=import_disabled.body)
    assert_eq(
      read_text_or_empty(home + "/skills/.disabled-import/SKILL.md"),
      "# import\n",
    )
    let import_deleted = request_ok(
      port,
      "DELETE",
      "/api/skills/import",
      token,
      None,
      None,
    )
    assert_eq(import_deleted.status, 204, msg=import_deleted.body)
    assert_eq(
      read_text_or_empty(home + "/skills/.disabled-import/SKILL.md"),
      "",
    )
    let audits = registry_audit(home)
    assert_eq(registry_audit_actions(audits, "skill_import").length(), 0)
    let dels = registry_audit_actions(audits, "skill_delete")
    assert_eq(dels.length(), 3)
    assert_eq(dels[0].ok, true)
    assert_eq(dels[1].ok, false)
    assert_eq(dels[2].ok, true)
    let updates = registry_audit_actions(audits, "skill_update")
    assert_eq(updates.length(), 4)
    assert_eq(updates[0].ok, true)
    assert_eq(updates[1].ok, false)
    assert_eq(updates[2].ok, true)
    assert_eq(updates[3].ok, true)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
