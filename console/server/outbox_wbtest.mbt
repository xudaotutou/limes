///|
/// Derived-projection outbox API and reconciler tests (ADR 0037 Phase 4a): exact route and
/// Allow rules, auth-before-404/405, GET validation and facts, POST validation, the explicit
/// boundary marking rows done, a forced catalog write failure leaving a visible failed fact
/// while the mutation still succeeds, explicit reconcile repair and idempotence, bounded
/// batches in id order, and the guarantee that reconciling does not change MCP/tool/audit
/// facts.
///
/// A fresh console home always records one `toolhost` outbox row at startup (`save_toolhost`
/// during the initial toolhost state refresh), so the baseline summary is one `done` row;
/// tests assert that baseline explicitly rather than hiding it.

///|
fn outbox_resp_object(resp : Resp) -> Map[String, @json.Json] {
  as_object(parse_json(resp.body))
}

///|
fn outbox_resp_rows(resp : Resp) -> Array[Map[String, @json.Json]] {
  let rows : Array[Map[String, @json.Json]] = []
  for item in rj_array(outbox_resp_object(resp), "rows") {
    rows.push(as_object(item))
  }
  rows
}

///|
fn outbox_resp_results(resp : Resp) -> Array[Map[String, @json.Json]] {
  let rows : Array[Map[String, @json.Json]] = []
  for item in rj_array(outbox_resp_object(resp), "results") {
    rows.push(as_object(item))
  }
  rows
}

///|
fn outbox_resp_summary(resp : Resp) -> Map[String, @json.Json] {
  rj_object(outbox_resp_object(resp), "summary")
}

///|
fn outbox_server_body(name : String, sessions : String) -> String {
  "{\"name\":\"" +
  name +
  "\",\"url\":\"http://127.0.0.1:9876/mcp\",\"auth_header\":\"\"" +
  sessions +
  "}"
}

///|
fn outbox_toolhost_snapshot(toolhost : @db.ToolhostRow?) -> String {
  match toolhost {
    Some(row) =>
      row.mode +
      "|" +
      row.url +
      "|" +
      row.image +
      "|" +
      row.status +
      "|" +
      row.detail +
      "|" +
      row.updated_at.to_string()
    None => "none"
  }
}

///|
test "outbox: routes match exactly with GET,HEAD and POST /reconcile" {
  let outbox = match_route("/api/outbox")
  assert_true(outbox.kind is Outbox)
  assert_eq(outbox.allow, "GET,HEAD")
  assert_eq(route_allows(outbox, @http.Get), true)
  assert_eq(route_allows(outbox, @http.Head), true)
  assert_eq(route_allows(outbox, @http.Post), false)
  assert_eq(route_allows(outbox, @http.Put), false)
  assert_eq(route_allows(outbox, @http.Delete), false)
  let reconcile = match_route("/api/outbox/reconcile")
  assert_true(reconcile.kind is OutboxReconcile)
  assert_eq(reconcile.allow, "POST")
  assert_eq(route_allows(reconcile, @http.Post), true)
  assert_eq(route_allows(reconcile, @http.Get), false)
  assert_eq(route_allows(reconcile, @http.Head), false)
  assert_eq(route_allows(reconcile, @http.Put), false)
  assert_eq(route_allows(reconcile, @http.Delete), false)
  // Exact-path semantics: trailing slashes, extra segments and query strings are not these
  // routes and fall through to the static catch-all.
  for
    path in [
      "/api/outbox/", "/api/outbox/1", "/api/outbox?limit=1", "/api/outbox/reconcile/",
      "/api/outbox/reconcile/x", "/api/outbox/reconcile?limit=1", "/api/outbox/reconcile/extra",
    ] {
    assert_true(match_route(path).kind is Static, msg=path)
  }
}

///|
test "outbox: detail parsing is tolerant and unknown-action error is factual" {
  for raw in ["", "   ", "{", "[]", "\"text\"", "null", "123"] {
    let detail = as_object(outbox_detail_json(raw))
    assert_eq(detail.length(), 0, msg=raw)
  }
  let parsed = as_object(
    outbox_detail_json("{\"reason\":\"delete_mcp_server\"}"),
  )
  assert_eq(field_string(parsed, "reason"), "delete_mcp_server")
  assert_eq(
    outbox_unknown_action_error("echo"),
    "no reconciler handler for outbox action \"echo\"",
  )
  assert_eq(
    outbox_unknown_action_error(""),
    "no reconciler handler for outbox action \"\"",
  )
}

///|
async test "outbox API: auth-before-404/405, GET defaults and validation, POST limits and empty open set" {
  let home = new_home("limes-console-outbox-api")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Auth runs before route/method: both routes need the person bearer token, and an
    // unauthenticated wrong-method request still carries the route's Allow header.
    let unauth_get = request_ok(port, "GET", "/api/outbox", None, None, None)
    assert_eq(unauth_get.status, 401)
    assert_eq(header_of(unauth_get, "www-authenticate"), "Bearer")
    let unauth_post = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      None,
      None,
      None,
    )
    assert_eq(unauth_post.status, 401)
    assert_eq(header_of(unauth_post, "www-authenticate"), "Bearer")
    let unauth_post_outbox = request_ok(
      port,
      "POST",
      "/api/outbox",
      None,
      None,
      None,
    )
    assert_eq(unauth_post_outbox.status, 401)
    assert_eq(header_of(unauth_post_outbox, "allow"), "GET,HEAD")
    let unauth_get_reconcile = request_ok(
      port,
      "GET",
      "/api/outbox/reconcile",
      None,
      None,
      None,
    )
    assert_eq(unauth_get_reconcile.status, 401)
    assert_eq(header_of(unauth_get_reconcile, "allow"), "POST")

    // 405 + Allow for every verb the route does not take; no body.
    for verb in ["POST", "PUT", "DELETE"] {
      let resp = request_ok(port, verb, "/api/outbox", token, None, None)
      assert_eq(resp.status, 405, msg=verb)
      assert_eq(header_of(resp, "allow"), "GET,HEAD")
      assert_eq(resp.body, "")
    }
    for verb in ["HEAD", "PUT", "DELETE"] {
      let resp = request_ok(
        port,
        verb,
        "/api/outbox/reconcile",
        token,
        None,
        None,
      )
      assert_eq(resp.status, 405, msg=verb)
      assert_eq(header_of(resp, "allow"), "POST")
      assert_eq(resp.body, "")
    }
    let head = request_ok(port, "HEAD", "/api/outbox", token, None, None)
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    assert_true(header_of(head, "content-length").length() > 0)

    // Default GET: status "open" (the open set is empty at a fresh startup), limit 50, the
    // summary always present, newest-first rows empty.
    let empty = request_ok(port, "GET", "/api/outbox", token, None, None)
    assert_eq(empty.status, 200)
    let empty_obj = outbox_resp_object(empty)
    assert_eq(field_string(empty_obj, "status"), "open")
    assert_eq(field_int(empty_obj, "limit"), 50)
    assert_eq(field_int(outbox_resp_summary(empty), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(empty), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(empty), "done"), 1)
    assert_eq(outbox_resp_rows(empty).length(), 0)

    // Every allowed status filter; the startup toolhost row is the one done fact.
    for status in ["open", "pending", "failed", "done", "all"] {
      let resp = request_ok(
        port,
        "GET",
        "/api/outbox?status=" + status,
        token,
        None,
        None,
      )
      assert_eq(resp.status, 200, msg=status)
      assert_eq(field_string(outbox_resp_object(resp), "status"), status)
      let rows = outbox_resp_rows(resp)
      if status == "done" || status == "all" {
        assert_eq(rows.length(), 1, msg=status)
        assert_eq(field_string(rows[0], "fact_kind"), "toolhost", msg=status)
        assert_eq(field_string(rows[0], "fact_id"), "singleton", msg=status)
        assert_eq(field_string(rows[0], "status"), "done", msg=status)
      } else {
        assert_eq(rows.length(), 0, msg=status)
      }
    }
    for
      bad in [
        "status=queued", "status=", "status=OPEN", "status=openx", "status=%20",
        "status=done%20",
      ] {
      let resp = request_ok(
        port,
        "GET",
        "/api/outbox?" + bad,
        token,
        None,
        None,
      )
      assert_eq(resp.status, 400, msg=bad)
      assert_true(
        resp.body.contains(
          "status must be one of open, pending, failed, done, all",
        ),
        msg=bad + ": " + resp.body,
      )
      assert_true(
        resp.body.contains("default open"),
        msg=bad + ": " + resp.body,
      )
    }

    // limit: invalid values are 400 naming the rule; valid values are returned effective
    // (positive values above the max clamp to 200, mirroring GET /api/audit).
    for
      bad in [
        "limit=abc", "limit=0", "limit=-1", "limit=", "limit=1.5", "limit=50x", "limit=%20",
      ] {
      let resp = request_ok(
        port,
        "GET",
        "/api/outbox?" + bad,
        token,
        None,
        None,
      )
      assert_eq(resp.status, 400, msg=bad)
      assert_true(
        resp.body.contains(
          "limit must be a positive integer (default 50, max 200)",
        ),
        msg=bad + ": " + resp.body,
      )
    }
    let clamped = request_ok(
      port,
      "GET",
      "/api/outbox?limit=99999",
      token,
      None,
      None,
    )
    assert_eq(clamped.status, 200)
    assert_eq(field_int(outbox_resp_object(clamped), "limit"), 200)
    let exact = request_ok(
      port,
      "GET",
      "/api/outbox?limit=200",
      token,
      None,
      None,
    )
    assert_eq(field_int(outbox_resp_object(exact), "limit"), 200)
    let one = request_ok(port, "GET", "/api/outbox?limit=1", token, None, None)
    assert_eq(field_int(outbox_resp_object(one), "limit"), 1)

    // POST reconcile: invalid limit is 400 naming the default/max (20/100).
    for
      bad in [
        "limit=abc", "limit=0", "limit=-1", "limit=", "limit=1.5", "limit=20x", "limit=%20",
      ] {
      let resp = request_ok(
        port,
        "POST",
        "/api/outbox/reconcile?" + bad,
        token,
        None,
        None,
      )
      assert_eq(resp.status, 400, msg=bad)
      assert_true(
        resp.body.contains(
          "limit must be a positive integer (default 20, max 100)",
        ),
        msg=bad + ": " + resp.body,
      )
    }
    // Empty open set: 200 facts with zero processing and the full summary, no body needed.
    let reconciled = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(reconciled.status, 200)
    let reconciled_obj = outbox_resp_object(reconciled)
    assert_eq(field_int(reconciled_obj, "processed"), 0)
    assert_eq(field_int(reconciled_obj, "done"), 0)
    assert_eq(field_int(reconciled_obj, "failed"), 0)
    assert_eq(outbox_resp_results(reconciled).length(), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "done"), 1)
    // No body is required and any body is ignored.
    let with_body = reg_json(
      port, "POST", "/api/outbox/reconcile", token, "{\"ignored\":true}",
    )
    assert_eq(with_body.status, 200, msg=with_body.body)
    assert_eq(field_int(outbox_resp_object(with_body), "processed"), 0)
    // An oversized limit clamps instead of failing.
    let clamped_post = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile?limit=99999",
      token,
      None,
      None,
    )
    assert_eq(clamped_post.status, 200, msg=clamped_post.body)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "outbox: explicit boundary marks the refresh row done and GET shows the facts" {
  let home = new_home("limes-console-outbox-boundary")
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let created = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      outbox_server_body("boundary_server", ""),
    )
    assert_eq(created.status, 201, msg=created.body)

    // The explicit boundary materialized the catalogs and marked the new row done; the
    // open set is empty and the summary counts the startup toolhost row plus this one.
    let open = request_ok(port, "GET", "/api/outbox", token, None, None)
    assert_eq(open.status, 200)
    assert_eq(outbox_resp_rows(open).length(), 0)
    assert_eq(field_int(outbox_resp_summary(open), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "done"), 2)

    // status=all is newest first and carries the full locked row shape.
    let all = request_ok(
      port,
      "GET",
      "/api/outbox?status=all",
      token,
      None,
      None,
    )
    assert_eq(all.status, 200)
    let rows = outbox_resp_rows(all)
    assert_eq(rows.length(), 2)
    let row = rows[0]
    assert_true(field_int(row, "id") > field_int(rows[1], "id"))
    assert_true(field_int(row, "created_at") > 0)
    assert_eq(field_string(row, "fact_kind"), "mcp_server")
    assert_eq(field_string(row, "fact_id"), "boundary_server")
    assert_eq(field_string(row, "action"), "refresh_mcp_catalogs")
    assert_eq(field_string(row, "target"), "mcp/catalogs")
    assert_eq(field_int(row, "attempts"), 1)
    assert_eq(field_string(row, "status"), "done")
    assert_eq(field_string(row, "last_error"), "")
    let detail = rj_object(row, "detail")
    assert_eq(field_string(detail, "reason"), "upsert_mcp_server")
    assert_eq(field_string(rows[1], "fact_kind"), "toolhost")
    assert_eq(field_string(rows[1], "fact_id"), "singleton")

    // Status filters and newest-first limiting.
    assert_eq(
      outbox_resp_rows(
        request_ok(port, "GET", "/api/outbox?status=done", token, None, None),
      ).length(),
      2,
    )
    for status in ["open", "pending", "failed"] {
      assert_eq(
        outbox_resp_rows(
          request_ok(
            port,
            "GET",
            "/api/outbox?status=" + status,
            token,
            None,
            None,
          ),
        ).length(),
        0,
        msg=status,
      )
    }
    let newest = outbox_resp_rows(
      request_ok(
        port,
        "GET",
        "/api/outbox?status=all&limit=1",
        token,
        None,
        None,
      ),
    )
    assert_eq(newest.length(), 1)
    assert_eq(field_string(newest[0], "fact_kind"), "mcp_server")

    // The catalog was written and carries the new server.
    assert_true(path_is_regular(home + "/mcp/catalog.json"))
    let catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(catalog.contains("boundary_server"), msg=catalog)

    // An enqueued row forces an actual idempotent write even when the effective signature
    // is unchanged: delete the catalog, then PUT the same values. The mutation enqueues a
    // row and the explicit boundary repairs the missing catalog and marks the row done.
    @fs.remove(home + "/mcp/catalog.json", recursive=true, allow_missing=true)
    assert_true(!path_is_regular(home + "/mcp/catalog.json"))
    let same = reg_json(
      port, "PUT", "/api/mcp-servers/boundary_server", token, "{\"enabled\":true}",
    )
    assert_eq(same.status, 200, msg=same.body)
    assert_true(path_is_regular(home + "/mcp/catalog.json"))
    assert_true(
      read_text_or_empty(home + "/mcp/catalog.json").contains("boundary_server"),
    )
    let rows_after_same = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox?status=all", token, None, None),
    )
    assert_eq(rows_after_same.length(), 3)
    assert_eq(field_string(rows_after_same[0], "fact_kind"), "mcp_server")
    assert_eq(field_string(rows_after_same[0], "status"), "done")
    assert_eq(field_int(rows_after_same[0], "attempts"), 1)
    assert_eq(
      field_int(
        outbox_resp_summary(
          request_ok(port, "GET", "/api/outbox", token, None, None),
        ),
        "done",
      ),
      3,
    )

    // Reconcile with nothing open is a no-op fact set and records no audit row.
    let audit_before = registry_audit(home).length()
    let reconciled = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(reconciled.status, 200)
    let reconciled_obj = outbox_resp_object(reconciled)
    assert_eq(field_int(reconciled_obj, "processed"), 0)
    assert_eq(field_int(reconciled_obj, "done"), 0)
    assert_eq(field_int(reconciled_obj, "failed"), 0)
    assert_eq(outbox_resp_results(reconciled).length(), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "done"), 3)
    assert_eq(registry_audit(home).length(), audit_before)
    // The MCP server fact is untouched.
    let servers = request_ok(port, "GET", "/api/mcp-servers", token, None, None)
    assert_eq(servers.status, 200)
    assert_true(servers.body.contains("boundary_server"))

    // With no open row and an unchanged signature, a read-side refresh does no file I/O:
    // a deleted catalog is not rewritten by GET /api/tools (only an explicit boundary or
    // the person-triggered reconcile writes).
    @fs.remove(home + "/mcp/catalog.json", recursive=true, allow_missing=true)
    let tools = request_ok(port, "GET", "/api/tools", token, None, None)
    assert_eq(tools.status, 200)
    assert_true(!path_is_regular(home + "/mcp/catalog.json"))
    let rows_final = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox?status=all", token, None, None),
    )
    assert_eq(rows_final.length(), 3)
    assert_eq(field_int(rows_final[0], "attempts"), 1)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "outbox: forced catalog write failure is a failed fact; reconcile repairs it" {
  let home = new_home("limes-console-outbox-repair")
  // A regular file at <home>/mcp blocks both startup and the explicit-boundary catalog
  // write (the directory cannot be created).
  @fs.write_text(home + "/mcp", "not a directory") catch {
    error => abort("write catalog blocker: " + error.to_string())
  }
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Startup materialization failed: the toolhost row is open/failed with the factual
    // error, and no catalog file exists.
    let startup = request_ok(port, "GET", "/api/outbox", token, None, None)
    assert_eq(startup.status, 200)
    let startup_rows = outbox_resp_rows(startup)
    assert_eq(startup_rows.length(), 1)
    assert_eq(field_string(startup_rows[0], "fact_kind"), "toolhost")
    assert_eq(field_string(startup_rows[0], "fact_id"), "singleton")
    assert_eq(field_string(startup_rows[0], "status"), "failed")
    assert_eq(field_int(startup_rows[0], "attempts"), 1)
    let startup_error = field_string(startup_rows[0], "last_error")
    assert_true(
      startup_error.contains("cannot create the MCP catalog directory"),
      msg=startup_error,
    )
    assert_eq(field_int(outbox_resp_summary(startup), "failed"), 1)
    assert_eq(field_int(outbox_resp_summary(startup), "done"), 0)
    assert_true(!path_is_regular(home + "/mcp/catalog.json"))

    // The person mutation still succeeds: the catalog failure is a fact, not a request
    // failure. Its row is also left failed with the same factual error.
    let created = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      outbox_server_body("repair_server", ""),
    )
    assert_eq(created.status, 201, msg=created.body)
    let open = request_ok(port, "GET", "/api/outbox", token, None, None)
    assert_eq(open.status, 200)
    let open_rows = outbox_resp_rows(open)
    assert_eq(open_rows.length(), 2)
    let failed_row = open_rows[0]
    assert_eq(field_string(failed_row, "fact_kind"), "mcp_server")
    assert_eq(field_string(failed_row, "fact_id"), "repair_server")
    assert_eq(field_string(failed_row, "action"), "refresh_mcp_catalogs")
    assert_eq(field_string(failed_row, "target"), "mcp/catalogs")
    assert_eq(field_string(failed_row, "status"), "failed")
    assert_eq(field_int(failed_row, "attempts"), 1)
    let last_error = field_string(failed_row, "last_error")
    assert_true(
      last_error.contains("cannot create the MCP catalog directory"),
      msg=last_error,
    )
    assert_true(
      !last_error.contains("limes-console: warning:"),
      msg="last_error must be the factual error, not a log line: " + last_error,
    )
    assert_eq(field_int(outbox_resp_summary(open), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "failed"), 2)
    assert_eq(field_int(outbox_resp_summary(open), "done"), 0)
    // The failed state is also visible under status=failed and status=all.
    assert_eq(
      outbox_resp_rows(
        request_ok(port, "GET", "/api/outbox?status=failed", token, None, None),
      ).length(),
      2,
    )
    assert_eq(
      outbox_resp_rows(
        request_ok(port, "GET", "/api/outbox?status=all", token, None, None),
      ).length(),
      2,
    )
    assert_eq(
      outbox_resp_rows(
        request_ok(port, "GET", "/api/outbox?status=pending", token, None, None),
      ).length(),
      0,
    )
    // The MCP server fact itself was stored despite the projection failure.
    let servers = request_ok(port, "GET", "/api/mcp-servers", token, None, None)
    assert_eq(servers.status, 200)
    assert_true(servers.body.contains("repair_server"))

    // Remove the blocker: the person-triggered reconcile materializes once, marks both rows
    // done and reports facts.
    @fs.remove(home + "/mcp", recursive=true, allow_missing=true)
    let reconciled = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(reconciled.status, 200, msg=reconciled.body)
    let reconciled_obj = outbox_resp_object(reconciled)
    assert_eq(field_int(reconciled_obj, "processed"), 2)
    assert_eq(field_int(reconciled_obj, "done"), 2)
    assert_eq(field_int(reconciled_obj, "failed"), 0)
    let results = outbox_resp_results(reconciled)
    assert_eq(results.length(), 2)
    assert_true(field_int(results[0], "id") < field_int(results[1], "id"))
    assert_eq(field_string(results[0], "fact_kind"), "toolhost")
    assert_eq(field_string(results[0], "status"), "done")
    assert_eq(field_string(results[0], "last_error"), "")
    assert_eq(field_string(results[1], "fact_kind"), "mcp_server")
    assert_eq(field_string(results[1], "fact_id"), "repair_server")
    assert_eq(field_string(results[1], "action"), "refresh_mcp_catalogs")
    assert_eq(field_string(results[1], "status"), "done")
    assert_eq(field_string(results[1], "last_error"), "")
    assert_eq(field_int(outbox_resp_summary(reconciled), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(reconciled), "done"), 2)

    // The catalog now exists and carries the server; the open set is empty and the done
    // facts are visible with attempts incremented and last_error cleared.
    assert_true(path_is_regular(home + "/mcp/catalog.json"))
    let catalog = read_text_or_empty(home + "/mcp/catalog.json")
    assert_true(catalog.contains("repair_server"), msg=catalog)
    let open_after = request_ok(port, "GET", "/api/outbox", token, None, None)
    assert_eq(outbox_resp_rows(open_after).length(), 0)
    assert_eq(field_int(outbox_resp_summary(open_after), "done"), 2)
    let all_after = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox?status=all", token, None, None),
    )
    assert_eq(all_after.length(), 2)
    assert_eq(field_string(all_after[0], "fact_kind"), "mcp_server")
    assert_eq(field_string(all_after[0], "status"), "done")
    assert_eq(field_int(all_after[0], "attempts"), 2)
    assert_eq(field_string(all_after[0], "last_error"), "")
    assert_eq(field_string(all_after[1], "fact_kind"), "toolhost")
    assert_eq(field_string(all_after[1], "status"), "done")
    assert_eq(field_int(all_after[1], "attempts"), 3)

    // A second reconcile has nothing to do: processed 0 and unchanged summary.
    let again = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(again.status, 200)
    let again_obj = outbox_resp_object(again)
    assert_eq(field_int(again_obj, "processed"), 0)
    assert_eq(field_int(again_obj, "done"), 0)
    assert_eq(field_int(again_obj, "failed"), 0)
    assert_eq(outbox_resp_results(again).length(), 0)
    assert_eq(field_int(outbox_resp_summary(again), "done"), 2)

    // Repair did not change the MCP server fact.
    let servers_after = request_ok(
      port,
      "GET",
      "/api/mcp-servers",
      token,
      None,
      None,
    )
    assert_eq(servers_after.body, servers.body)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "outbox: reconcile is bounded by id, idempotent, and changes no MCP/tool/audit facts" {
  let home = new_home("limes-console-outbox-bounded")
  // A real session directory lets the allowlisted server's per-session catalog be written
  // too (the allowlist keeps it out of the session-less global catalog).
  @fs.mkdir(home + "/sessions/sess-1", recursive=true, allow_existing=true)
  @fs.write_text(home + "/mcp", "not a directory") catch {
    error => abort("write catalog blocker: " + error.to_string())
  }
  let config = registry_config(home, [])
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // One server with an allowlist: upsert and allowlist each enqueue a refresh row, so the
    // open set is toolhost + mcp_server + mcp_server (ids 1, 2, 3) while the write is blocked.
    let created = reg_json(
      port,
      "POST",
      "/api/mcp-servers",
      token,
      outbox_server_body("multi_server", ",\"sessions\":[\"sess-1\"]"),
    )
    assert_eq(created.status, 201, msg=created.body)
    let blocked = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox", token, None, None),
    )
    assert_eq(blocked.length(), 3)
    for row in blocked {
      assert_eq(field_string(row, "status"), "failed")
      assert_eq(field_string(row, "action"), "refresh_mcp_catalogs")
    }

    // Capture every fact the reconciler must leave alone: MCP server rows and allowlist,
    // tool rows (none), audit rows, and the toolhost row.
    let mcp_before = request_ok(
        port,
        "GET",
        "/api/mcp-servers",
        token,
        None,
        None,
      ).body
    let allow_before = match
      @db.list_mcp_server_allowlist(home, "multi_server") {
      Ok(value) => value
      Err(error) => abort("read allowlist: " + error)
    }
    assert_eq(allow_before.join(","), "sess-1")
    let tools_before = match @db.list_tools(home) {
      Ok(value) => value.length()
      Err(error) => abort("list tools: " + error)
    }
    let audit_before = registry_audit(home).length()
    let toolhost_before = outbox_toolhost_snapshot(
      match @db.get_toolhost(home) {
        Ok(value) => value
        Err(error) => abort("get toolhost: " + error)
      },
    )

    // Removing the blocker lets reconcile repair the catalog; the first batch is bounded to
    // two rows (id order: toolhost 1, upsert 2), leaving row 3 open for the next batch.
    @fs.remove(home + "/mcp", recursive=true, allow_missing=true)
    let first = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile?limit=2",
      token,
      None,
      None,
    )
    assert_eq(first.status, 200, msg=first.body)
    let first_obj = outbox_resp_object(first)
    assert_eq(field_int(first_obj, "processed"), 2)
    assert_eq(field_int(first_obj, "done"), 2)
    assert_eq(field_int(first_obj, "failed"), 0)
    let first_results = outbox_resp_results(first)
    assert_eq(first_results.length(), 2)
    assert_eq(field_int(first_results[0], "id"), 1)
    assert_eq(field_int(first_results[1], "id"), 2)
    assert_eq(field_string(first_results[0], "fact_kind"), "toolhost")
    assert_eq(field_string(first_results[1], "fact_kind"), "mcp_server")
    assert_eq(field_string(first_results[1], "fact_id"), "multi_server")
    assert_eq(field_int(outbox_resp_summary(first), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(first), "failed"), 1)
    assert_eq(field_int(outbox_resp_summary(first), "done"), 2)
    let remaining = outbox_resp_rows(
      request_ok(port, "GET", "/api/outbox", token, None, None),
    )
    assert_eq(remaining.length(), 1)
    assert_eq(field_int(remaining[0], "id"), 3)
    assert_eq(field_string(remaining[0], "fact_kind"), "mcp_server")
    assert_eq(field_string(remaining[0], "fact_id"), "multi_server")
    assert_eq(field_string(remaining[0], "status"), "failed")
    assert_true(path_is_regular(home + "/mcp/catalog.json"))
    assert_true(path_is_regular(home + "/mcp/catalogs/sess-1.json"))
    assert_true(
      read_text_or_empty(home + "/mcp/catalogs/sess-1.json").contains(
        "multi_server",
      ),
      msg="the allowlisted server's per-session catalog was materialized",
    )

    // The next batch drains row 3 and is idempotent; the third reconcile is empty.
    let second = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(second.status, 200, msg=second.body)
    let second_obj = outbox_resp_object(second)
    assert_eq(field_int(second_obj, "processed"), 1)
    assert_eq(field_int(second_obj, "done"), 1)
    assert_eq(field_int(second_obj, "failed"), 0)
    let second_results = outbox_resp_results(second)
    assert_eq(second_results.length(), 1)
    assert_eq(field_int(second_results[0], "id"), 3)
    assert_eq(field_string(second_results[0], "status"), "done")
    assert_eq(field_int(outbox_resp_summary(second), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(second), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(second), "done"), 3)
    assert_eq(
      outbox_resp_rows(
        request_ok(port, "GET", "/api/outbox", token, None, None),
      ).length(),
      0,
    )
    let third = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      token,
      None,
      None,
    )
    assert_eq(field_int(outbox_resp_object(third), "processed"), 0)
    assert_eq(field_int(outbox_resp_object(third), "done"), 0)
    assert_eq(field_int(outbox_resp_object(third), "failed"), 0)

    // Every captured fact is unchanged: reconciling is storage maintenance only.
    let mcp_after = request_ok(
        port,
        "GET",
        "/api/mcp-servers",
        token,
        None,
        None,
      ).body
    assert_eq(mcp_after, mcp_before, msg="MCP server rows must not change")
    let allow_after = match
      @db.list_mcp_server_allowlist(home, "multi_server") {
      Ok(value) => value
      Err(error) => abort("read allowlist: " + error)
    }
    assert_eq(allow_after.join(","), allow_before.join(","))
    let tools_after = match @db.list_tools(home) {
      Ok(value) => value.length()
      Err(error) => abort("list tools: " + error)
    }
    assert_eq(tools_after, tools_before)
    let audit_after = registry_audit(home).length()
    assert_eq(
      audit_after,
      audit_before,
      msg="reconcile records no audit row and changes no audit fact",
    )
    let toolhost_after = outbox_toolhost_snapshot(
      match @db.get_toolhost(home) {
        Ok(value) => value
        Err(error) => abort("get toolhost: " + error)
      },
    )
    assert_eq(toolhost_after, toolhost_before)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "outbox: a startup explicit boundary resolves failed catalog rows once the blocker is gone" {
  let home = new_home("limes-console-outbox-restart")
  // First process: startup materialization fails because a regular file blocks <home>/mcp.
  @fs.write_text(home + "/mcp", "not a directory") catch {
    error => abort("write catalog blocker: " + error.to_string())
  }
  with_configured_app(registry_config(home, []), @launcher.Launcher::Noop, port => {
    let startup = request_ok(
      port,
      "GET",
      "/api/outbox",
      Some(TOKEN),
      None,
      None,
    )
    let rows = outbox_resp_rows(startup)
    assert_eq(rows.length(), 1)
    assert_eq(field_string(rows[0], "fact_kind"), "toolhost")
    assert_eq(field_string(rows[0], "status"), "failed")
    assert_eq(field_int(outbox_resp_summary(startup), "failed"), 1)
    assert_true(!path_is_regular(home + "/mcp/catalog.json"))
  })
  // Remove the blocker, then start a new process on the same home. Startup is an existing
  // explicit boundary (not a background retry loop and not the reconcile API): it
  // materializes the derived catalogs and resolves the open refresh row.
  @fs.remove(home + "/mcp", recursive=true, allow_missing=true)
  with_configured_app(registry_config(home, []), @launcher.Launcher::Noop, port => {
    let open = request_ok(port, "GET", "/api/outbox", Some(TOKEN), None, None)
    assert_eq(outbox_resp_rows(open).length(), 0)
    assert_eq(field_int(outbox_resp_summary(open), "pending"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "failed"), 0)
    assert_eq(field_int(outbox_resp_summary(open), "done"), 1)
    let all = request_ok(
      port,
      "GET",
      "/api/outbox?status=all",
      Some(TOKEN),
      None,
      None,
    )
    let rows = outbox_resp_rows(all)
    assert_eq(rows.length(), 1)
    assert_eq(field_string(rows[0], "fact_kind"), "toolhost")
    assert_eq(field_string(rows[0], "fact_id"), "singleton")
    assert_eq(field_string(rows[0], "status"), "done")
    // One failed attempt at first startup + one successful attempt at this startup.
    assert_eq(field_int(rows[0], "attempts"), 2)
    assert_true(path_is_regular(home + "/mcp/catalog.json"))
    // The person-triggered reconciler remains a no-op on the clean open set.
    let reconciled = request_ok(
      port,
      "POST",
      "/api/outbox/reconcile",
      Some(TOKEN),
      None,
      None,
    )
    assert_eq(field_int(outbox_resp_object(reconciled), "processed"), 0)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
