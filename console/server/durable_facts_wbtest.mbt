///|
/// Route and API tests for `GET /api/sessions/{id}/journal` (ADR 0037 durable read model):
/// exact routing with `Allow: GET`, auth-before-404, malformed id 400, unknown session 404
/// equal to `/events`, launch facts (`available:false`), verified and stale checkpoints,
/// torn journal warnings, no recommendation wording, no audit row and no file writes.

// --- fixtures (host journal format, hashes computed independently) -------------------------

///|
const JOURNAL_SERVER_SHA_EMPTY_ARRAY : String = "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"

///|
const JOURNAL_SERVER_SHA_CHANGED : String = "597125caa8073a4dd534c8b2388a6113d2a2f8539fab91d987b9d4262205b13b"

///|
let journal_server_lines : String =
  #|{"data":{"task":"tidy the build"},"kind":"session.started","prev":"0000000000000000000000000000000000000000000000000000000000000000","seq":1,"ts":100,"v":1,"hash":"12cfe311593eedd8d96000590109255531fc42eb9ad129ec09f85e3f10e34b00"}
  #|{"data":{"call_id":"cmd-1","label":"make test"},"kind":"command.started","prev":"12cfe311593eedd8d96000590109255531fc42eb9ad129ec09f85e3f10e34b00","seq":2,"ts":101,"v":1,"hash":"307218dda053e1fd6781aafd9b61c15cb6b2f0cb68f68e56500a07a135ff0ee2"}
  #|{"data":{"call_id":"cmd-1","status":"succeeded"},"kind":"command.finished","prev":"307218dda053e1fd6781aafd9b61c15cb6b2f0cb68f68e56500a07a135ff0ee2","seq":3,"ts":102,"v":1,"hash":"d49f6b4938839c8eb89352fad22ead265019fc70123a380aa4e1a168b0dcc4e2"}
  #|{"data":{"call_id":"llm-1"},"kind":"llm.started","prev":"d49f6b4938839c8eb89352fad22ead265019fc70123a380aa4e1a168b0dcc4e2","seq":4,"ts":103,"v":1,"hash":"5b770e037338111d83d38876853ccc1fce60e6bfc0d8bc466523b82a2d1ac078"}

///|
fn journal_server_checkpoint(sha : String) -> String {
  "{\"journalSeq\":4,\"transcriptSha256\":\"" +
  sha +
  "\",\"transcriptBytes\":2,\"task\":\"tidy the build\",\"writtenAt\":110,\"resumeCount\":0," +
  "\"pendingCalls\":[{\"kind\":\"llm.started\",\"call_id\":\"llm-1\"}],\"waitingTasks\":[],\"inboxOffset\":12}"
}

// --- helpers -------------------------------------------------------------------------------

///|
fn journal_ascii_lower(text : String) -> String {
  let out = StringBuilder()
  for ch in text {
    out.write_char(ch.to_ascii_lowercase())
  }
  out.to_string()
}

///|
fn journal_assert_no_policy_words(text : String) -> Unit raise {
  let lower = journal_ascii_lower(text)
  for
    word in [
      "should", "recommend", "safe to retry", "retry", "suggest", "advice", "next action",
      "next step",
    ] {
    assert_true(
      !lower.contains(word),
      msg="policy wording " + word + " in " + text,
    )
  }
}

///|
fn journal_obj_field(
  obj : Map[String, @json.Json],
  key : String,
) -> Map[String, @json.Json] {
  match obj.get(key) {
    Some(value) => as_object(value)
    None => abort("missing JSON object field " + key)
  }
}

///|
fn journal_arr_field(
  obj : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] {
  match obj.get(key) {
    Some(value) => as_array(value)
    None => abort("missing JSON array field " + key)
  }
}

///|
fn journal_int_field(obj : Map[String, @json.Json], key : String) -> Int32 {
  field_int(obj, key)
}

///|
fn journal_bool_field(obj : Map[String, @json.Json], key : String) -> Bool {
  field_bool(obj, key)
}

///|
fn journal_string_field(obj : Map[String, @json.Json], key : String) -> String {
  field_string(obj, key)
}

///|
fn journal_warning_at(warnings : Array[@json.Json], index : Int32) -> String {
  match warnings[index] {
    @json.Json::String(text) => text
    _ => abort("warning is not a JSON string")
  }
}

///|
async fn journal_write_session(
  home : String,
  id : String,
  journal_text : String?,
  checkpoint_text : String?,
  transcript_text : String?,
) -> Unit {
  let dir = @core.join_path(@core.join_path(home, "sessions"), id)
  write_at(
    dir + "/meta.json",
    "{\"session\":\"" +
    id +
    "\",\"task\":\"tidy the build\",\"turns\":1,\"cost_usd\":0.0,\"status\":\"stopped\",\"started\":\"epoch:100\"}",
  )
  match journal_text {
    Some(text) => write_at(dir + "/journal.jsonl", text)
    None => ()
  }
  match checkpoint_text {
    Some(text) => write_at(dir + "/checkpoints/latest.json", text)
    None => ()
  }
  match transcript_text {
    Some(text) => write_at(dir + "/memory/transcript.json", text)
    None => ()
  }
}

///|
async fn journal_audit_count(port : UInt16, token : String?) -> Int32 {
  let resp = request_ok(port, "GET", "/api/audit", token, None, None)
  if resp.status != 200 {
    return -1
  }
  let body = as_object(parse_json(resp.body))
  match body.get("events") {
    Some(value) => as_array(value).length()
    None => -1
  }
}

// --- route rules ---------------------------------------------------------------------------

///|
test "journal: route matches exactly and is GET-only with Allow: GET" {
  let route = match_route("/api/sessions/demo/journal")
  assert_true(route.kind is SessionJournal)
  assert_eq(route.raw_id, "demo")
  assert_eq(route.allow, "GET")
  assert_eq(route_allows(route, @http.Get), true)
  assert_eq(route_allows(route, @http.Head), false)
  assert_eq(route_allows(route, @http.Post), false)
  assert_eq(route_allows(route, @http.Put), false)
  assert_eq(route_allows(route, @http.Delete), false)
  // A suffixed session route matches an empty id (matchit behaviour); the handler then
  // rejects it as an invalid id.
  let empty = match_route("/api/sessions//journal")
  assert_true(empty.kind is SessionJournal)
  assert_eq(empty.raw_id, "")
  // Not the collection, not a trailing slash, not an extra segment, not another suffix.
  assert_true(match_route("/api/sessions").kind is Sessions)
  assert_true(match_route("/api/sessions/demo").kind is SessionDetail)
  assert_true(match_route("/api/sessions/demo/journal/").kind is Static)
  assert_true(match_route("/api/sessions/demo/journal/x").kind is Static)
  assert_true(match_route("/api/sessions/demo/events").kind is SessionEvents)
  assert_true(match_route("/api/sessions/demo/journals").kind is Static)
}

///|
async test "journal API: auth, 405/400/404, facts, unknown op, stale checkpoint, read-only, no audit" {
  let home = new_home("limes-console-journal-api")
  // Sessions: verified checkpoint, stale checkpoint, no journal, torn journal.
  journal_write_session(
    home,
    "verified",
    Some(journal_server_lines),
    Some(journal_server_checkpoint(JOURNAL_SERVER_SHA_EMPTY_ARRAY)),
    Some("[]"),
  )
  journal_write_session(
    home,
    "stale",
    Some(journal_server_lines),
    Some(journal_server_checkpoint(JOURNAL_SERVER_SHA_CHANGED)),
    Some("[]"),
  )
  journal_write_session(home, "nojournal", None, None, None)
  journal_write_session(
    home,
    "torn",
    Some(journal_server_lines + "\n{\"broken\":"),
    None,
    None,
  )
  // A journal outside the sessions root must never be reachable through a traversal id.
  write_at(home + "/outside/journal.jsonl", "TOP-SECRET-OUTSIDE")
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let audit_before = journal_audit_count(port, token)
    assert_eq(audit_before, 0)

    // --- auth runs before route/405/404 ------------------------------------------------
    let unauth = request_ok(
      port,
      "GET",
      "/api/sessions/verified/journal",
      None,
      None,
      None,
    )
    assert_eq(unauth.status, 401)
    assert_eq(header_of(unauth, "www-authenticate"), "Bearer")
    assert_eq(header_of(unauth, "allow"), "")
    assert_eq(unauth.body, "{\"error\":\"missing or invalid bearer token\"}")
    assert_true(!unauth.body.contains(TOKEN))
    // Unknown session without a token stays 401 (no existence oracle).
    let unauth_unknown = request_ok(
      port,
      "GET",
      "/api/sessions/nope/journal",
      None,
      None,
      None,
    )
    assert_eq(unauth_unknown.status, 401)
    // A wrong token is refused.
    let wrong = request_ok(
      port,
      "GET",
      "/api/sessions/verified/journal",
      Some("wrong-token"),
      None,
      None,
    )
    assert_eq(wrong.status, 401)
    // Wrong verbs with a token: 405 and `Allow: GET`, empty body.
    for verb in ["POST", "PUT", "DELETE", "PATCH", "HEAD"] {
      let response = request_ok(
        port,
        verb,
        "/api/sessions/verified/journal",
        token,
        None,
        None,
      )
      assert_eq(response.status, 405, msg=verb)
      assert_eq(header_of(response, "allow"), "GET", msg=verb)
      assert_eq(response.body, "", msg=verb)
    }
    // Unauthenticated wrong verb: 401 still carries the route's Allow header.
    let unauth_post = request_ok(
      port,
      "POST",
      "/api/sessions/verified/journal",
      None,
      None,
      None,
    )
    assert_eq(unauth_post.status, 401)
    assert_eq(header_of(unauth_post, "allow"), "GET")
    assert_eq(header_of(unauth_post, "www-authenticate"), "Bearer")

    // --- 400 invalid ids (before any filesystem read) ----------------------------------
    for
      path in [
        "/api/sessions/..%2f..%2fetc/journal", "/api/sessions/%00/journal", "/api/sessions//journal",
      ] {
      let response = request_ok(port, "GET", path, token, None, None)
      assert_eq(response.status, 400, msg=path)
      assert_true(
        field_string(as_object(parse_json(response.body)), "error").length() > 0,
        msg=path,
      )
      assert_true(!response.body.contains("TOP-SECRET"), msg=path)
      assert_true(!response.body.contains(journal_server_lines), msg=path)
    }

    // --- 404 unknown session is the same error as GET /events --------------------------
    let events_404 = request_ok(
      port,
      "GET",
      "/api/sessions/nope/events",
      token,
      None,
      None,
    )
    let journal_404 = request_ok(
      port,
      "GET",
      "/api/sessions/nope/journal",
      token,
      None,
      None,
    )
    assert_eq(events_404.status, 404)
    assert_eq(journal_404.status, 404)
    assert_eq(journal_404.body, events_404.body)
    assert_eq(
      field_string(as_object(parse_json(journal_404.body)), "error"),
      "no session with id \"nope\"",
    )

    // --- 200 valid facts, unknown started op, verified checkpoint ----------------------
    let session_dir = @core.join_path(
      @core.join_path(home, "sessions"),
      "verified",
    )
    let journal_path = session_dir + "/journal.jsonl"
    let checkpoint_path = session_dir + "/checkpoints/latest.json"
    let transcript_path = session_dir + "/memory/transcript.json"
    let meta_path = session_dir + "/meta.json"
    let before_journal = read_text_or_empty(journal_path)
    let before_checkpoint = read_text_or_empty(checkpoint_path)
    let before_transcript = read_text_or_empty(transcript_path)
    let before_meta = read_text_or_empty(meta_path)
    let before_entries = @fs.readdir(session_dir, sort=true)

    let ok = request_ok(
      port,
      "GET",
      "/api/sessions/verified/journal",
      token,
      None,
      None,
    )
    assert_eq(ok.status, 200, msg=ok.body)
    assert_eq(header_of(ok, "content-type"), "application/json")
    assert_true(!ok.body.contains(TOKEN))
    let body = as_object(parse_json(ok.body))
    assert_eq(journal_string_field(body, "session"), "verified")
    assert_eq(journal_bool_field(body, "available"), true)
    let events = journal_arr_field(body, "events")
    assert_eq(events.length(), 4)
    // Raw event ts/seq/kind/data stay as the host wrote them.
    let first = as_object(events[0])
    assert_eq(journal_int_field(first, "ts"), 100)
    assert_eq(journal_int_field(first, "seq"), 1)
    assert_eq(journal_string_field(first, "kind"), "session.started")
    assert_eq(
      journal_string_field(journal_obj_field(first, "data"), "task"),
      "tidy the build",
    )
    let last = as_object(events[3])
    assert_eq(journal_int_field(last, "ts"), 103)
    assert_eq(journal_int_field(last, "seq"), 4)
    assert_eq(journal_string_field(last, "kind"), "llm.started")
    assert_eq(
      journal_string_field(journal_obj_field(last, "data"), "call_id"),
      "llm-1",
    )
    let summary = journal_obj_field(body, "summary")
    assert_eq(journal_int_field(summary, "event_count"), 4)
    assert_eq(journal_int_field(summary, "returned_event_count"), 4)
    assert_eq(journal_bool_field(summary, "events_truncated"), false)
    assert_eq(journal_int_field(summary, "first_seq"), 1)
    assert_eq(journal_int_field(summary, "last_seq"), 4)
    assert_eq(journal_int_field(summary, "resume_count"), 0)
    let kinds = journal_obj_field(summary, "kinds")
    assert_eq(journal_int_field(kinds, "command.finished"), 1)
    assert_eq(journal_int_field(kinds, "command.started"), 1)
    assert_eq(journal_int_field(kinds, "llm.started"), 1)
    assert_eq(journal_int_field(kinds, "session.started"), 1)
    // cmd-1 finished; llm-1 started without a finished record stays unknown.
    let unknown = journal_arr_field(summary, "unknown")
    assert_eq(unknown.length(), 1)
    let unknown_llm = as_object(unknown[0])
    assert_eq(journal_string_field(unknown_llm, "kind"), "llm.started")
    assert_eq(journal_string_field(unknown_llm, "call_id"), "llm-1")
    assert_true(unknown_llm.get("label") is None)
    assert_true(unknown_llm.get("task_id") is None)
    let task_counts = journal_obj_field(summary, "task_counts")
    assert_eq(journal_int_field(task_counts, "requested"), 0)
    assert_eq(journal_int_field(task_counts, "started"), 0)
    assert_eq(journal_int_field(task_counts, "finished"), 0)
    assert_eq(journal_arr_field(summary, "waiting_tasks").length(), 0)
    let chain = journal_obj_field(summary, "chain")
    assert_eq(journal_string_field(chain, "state"), "verified")
    assert_eq(
      journal_string_field(chain, "reason"),
      "journal chain ok (4 records)",
    )
    let checkpoint = journal_obj_field(body, "checkpoint")
    assert_eq(journal_bool_field(checkpoint, "present"), true)
    assert_eq(journal_string_field(checkpoint, "state"), "verified")
    assert_eq(
      journal_string_field(checkpoint, "reason"),
      "checkpoint verified against the transcript and journal",
    )
    assert_eq(journal_int_field(checkpoint, "journal_seq"), 4)
    assert_eq(journal_int_field(checkpoint, "latest_journal_seq"), 4)
    assert_eq(journal_int_field(checkpoint, "events_after_checkpoint"), 0)
    assert_eq(journal_int_field(checkpoint, "resume_count"), 0)
    assert_eq(journal_int_field(checkpoint, "pending_calls"), 1)
    assert_eq(journal_int_field(checkpoint, "waiting_tasks"), 0)
    assert_eq(journal_int_field(checkpoint, "inbox_offset"), 12)
    assert_eq(
      journal_string_field(checkpoint, "transcript_sha256"),
      JOURNAL_SERVER_SHA_EMPTY_ARRAY,
    )
    assert_eq(journal_arr_field(body, "warnings").length(), 0)
    // Raw event numbers keep the host's integer spelling (no float `.0` rewriting).
    assert_true(ok.body.contains("\"ts\":100"))
    assert_true(!ok.body.contains("\"ts\":100.0"))
    assert_true(ok.body.contains("\"seq\":1"))
    assert_true(!ok.body.contains("\"seq\":110.0"))
    assert_true(ok.body.contains("\"kind\":\"session.started\""))
    assert_true(ok.body.contains("\"task\":\"tidy the build\""))
    journal_assert_no_policy_words(ok.body)

    // Read-only: every fixture byte and the directory listing are unchanged.
    assert_eq(read_text_or_empty(journal_path), before_journal)
    assert_eq(read_text_or_empty(checkpoint_path), before_checkpoint)
    assert_eq(read_text_or_empty(transcript_path), before_transcript)
    assert_eq(read_text_or_empty(meta_path), before_meta)
    assert_eq(@fs.readdir(session_dir, sort=true), before_entries)

    // --- 200 stale checkpoint: digest mismatch is reported, never repaired ------------
    let stale_resp = request_ok(
      port,
      "GET",
      "/api/sessions/stale/journal",
      token,
      None,
      None,
    )
    assert_eq(stale_resp.status, 200, msg=stale_resp.body)
    let stale_body = as_object(parse_json(stale_resp.body))
    assert_eq(journal_bool_field(stale_body, "available"), true)
    assert_eq(journal_arr_field(stale_body, "events").length(), 4)
    assert_eq(journal_arr_field(stale_body, "warnings").length(), 0)
    let stale_cp = journal_obj_field(stale_body, "checkpoint")
    assert_eq(journal_bool_field(stale_cp, "present"), true)
    assert_eq(journal_string_field(stale_cp, "state"), "stale")
    assert_eq(
      journal_string_field(stale_cp, "reason"),
      "checkpoint transcript digest is stale",
    )
    assert_eq(journal_int_field(stale_cp, "journal_seq"), 4)
    // The stale checkpoint's own recorded digest is reported; it is not rewritten.
    assert_eq(
      journal_string_field(stale_cp, "transcript_sha256"),
      JOURNAL_SERVER_SHA_CHANGED,
    )
    journal_assert_no_policy_words(stale_resp.body)
    // A stale checkpoint is a fact, not a retry/replay signal: nothing was modified.
    assert_true(
      read_text_or_empty(
        @core.join_path(@core.join_path(home, "sessions"), "stale") +
        "/checkpoints/latest.json",
      ).contains(JOURNAL_SERVER_SHA_CHANGED),
    )

    // --- 200 session directory without a journal: available:false + fact --------------
    let nojournal = request_ok(
      port,
      "GET",
      "/api/sessions/nojournal/journal",
      token,
      None,
      None,
    )
    assert_eq(nojournal.status, 200, msg=nojournal.body)
    let nojournal_body = as_object(parse_json(nojournal.body))
    assert_eq(journal_bool_field(nojournal_body, "available"), false)
    assert_eq(journal_arr_field(nojournal_body, "events").length(), 0)
    assert_eq(
      journal_int_field(
        journal_obj_field(nojournal_body, "summary"),
        "event_count",
      ),
      0,
    )
    assert_eq(
      journal_string_field(
        journal_obj_field(nojournal_body, "checkpoint"),
        "state",
      ),
      "missing",
    )
    let nojournal_warnings = journal_arr_field(nojournal_body, "warnings")
    assert_eq(nojournal_warnings.length(), 1)
    assert_true(
      journal_warning_at(nojournal_warnings, 0).contains("no journal.jsonl"),
    )
    journal_assert_no_policy_words(nojournal.body)

    // --- 200 torn journal: earlier events readable, warning + broken chain ------------
    let torn_resp = request_ok(
      port,
      "GET",
      "/api/sessions/torn/journal",
      token,
      None,
      None,
    )
    assert_eq(torn_resp.status, 200, msg=torn_resp.body)
    let torn_body = as_object(parse_json(torn_resp.body))
    assert_eq(journal_bool_field(torn_body, "available"), true)
    assert_eq(journal_arr_field(torn_body, "events").length(), 4)
    let torn_summary = journal_obj_field(torn_body, "summary")
    assert_eq(
      journal_string_field(journal_obj_field(torn_summary, "chain"), "state"),
      "broken",
    )
    let torn_warnings = journal_arr_field(torn_body, "warnings")
    assert_eq(torn_warnings.length(), 2)
    assert_true(
      journal_warning_at(torn_warnings, 0).contains(
        "journal line 5 is not valid JSON",
      ),
    )
    assert_eq(
      journal_warning_at(torn_warnings, 1),
      "journal hash chain does not verify: line 5 is not valid JSON",
    )
    journal_assert_no_policy_words(torn_resp.body)

    // --- exact paths: the route does not swallow trailing slash or siblings -----------
    let trailing = request_ok(
      port,
      "GET",
      "/api/sessions/verified/journal/",
      token,
      None,
      None,
    )
    assert_eq(trailing.status, 404)
    let sibling = request_ok(
      port,
      "GET",
      "/api/sessions/verified/events",
      token,
      None,
      None,
    )
    assert_eq(sibling.status, 200)

    // --- no audit action: journal reads append no audit row ---------------------------
    let audit_after = journal_audit_count(port, token)
    assert_eq(audit_after, audit_before)
  })
}
