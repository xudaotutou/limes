///|
/// Console audit read API (`GET,HEAD /api/audit`) and the schema-v6 `detail` JSON objects
/// that identify what a registry action targeted.
///
/// `console_audit.detail` is a small JSON object string (never a credential/secret value);
/// legacy rows and session-scoped actions leave it `""`, and the read API projects `""` (or
/// any non-object value) as `{}` so the response shape stays uniform.

// --- audit sink composition ---------------------------------------------------------------
//
// `console/core/audit.mbt` owns the audit vocabulary, entry shape and best-effort policy but
// no longer imports the SQLite adapter. The server is the composition root: it installs a
// sink that writes the same append-only `console_audit` rows through `console/db` and names
// `<home>/console.db` in failure warnings. Every `@core.record`/`@core.append` call site is
// unchanged.

///|
/// The SQLite-backed audit sink: one `append_audit` transaction per row (detail included),
/// with the store path used only for the best-effort warning text.
fn db_audit_sink() -> @core.ConsoleAuditSink {
  @core.ConsoleAuditSink::{
    append: fn(home, entry, detail) {
      @db.append_audit(
        home,
        entry.ts.reinterpret_as_int64(),
        entry.user,
        entry.action,
        entry.session,
        entry.ok,
        detail~,
      )
    },
    store_path: fn(home) { @db.control_db_path(home) },
  }
}

///|
/// Install the SQLite audit sink. Called by `build_state` before any request can record an
/// action; idempotent (installing again replaces the sink with the same functions).
fn install_db_audit_sink() -> Unit {
  @core.install_audit_sink(db_audit_sink())
}

///|
/// Decode one stored `detail` string into the JSON object returned by `GET /api/audit`.
/// Empty, malformed or non-object values become `{}` (legacy rows predate schema v6).
fn audit_detail_json(raw : String) -> @json.Json {
  let trimmed = raw.trim().to_owned()
  if trimmed.length() == 0 {
    return @json.Json::object(Map([]))
  }
  let parsed = @json.parse(trimmed) catch {
    _ => return @json.Json::object(Map([]))
  }
  match parsed {
    @json.Json::Object(fields) => @json.Json::object(fields)
    _ => @json.Json::object(Map([]))
  }
}

///|
/// Parse and validate the `GET /api/audit` query parameters, in the console's usual
/// last-occurrence-wins style:
///   - `limit`: absent -> 100; a positive decimal integer, clamped to 500; `0`, negatives,
///     non-digits and empty values are `400`.
///   - `before`: absent -> no cursor; a non-negative decimal seq that fits in a signed
///     64-bit SQLite integer (exclusive: only rows with `seq < before` are returned);
///     negatives, non-digits, empty values and out-of-range values are `400`.
fn parse_audit_query(
  req : @moonback.Request,
) -> Result[(Int32, Int64?), ApiError] {
  let mut raw_limit : String? = None
  let mut raw_before : String? = None
  for pair in req.query().iter() {
    let (name, value) = pair
    if name == "limit" {
      raw_limit = Some(value)
    }
    if name == "before" {
      raw_before = Some(value)
    }
  }
  let limit : Int32 = match raw_limit {
    None => 100
    Some(raw) =>
      match parse_u64(raw) {
        Some(value) if value == 0UL =>
          return Err(
            api_error(
              400,
              "limit must be a positive integer (default 100, max 500), got " +
              rust_quote(raw),
            ),
          )
        Some(value) if value > 500UL => 500
        Some(value) => value.to_int()
        None =>
          return Err(
            api_error(
              400,
              "limit must be a positive integer (default 100, max 500), got " +
              rust_quote(raw),
            ),
          )
      }
  }
  let before : Int64? = match raw_before {
    None => None
    Some(raw) =>
      match parse_u64(raw) {
        Some(value) if value <= 9223372036854775807UL =>
          Some(value.reinterpret_as_int64())
        _ =>
          return Err(
            api_error(
              400,
              "before must be a non-negative integer seq cursor, got " +
              rust_quote(raw),
            ),
          )
      }
  }
  Ok((limit, before))
}

///|
/// `GET,HEAD /api/audit?limit=N&before=SEQ` — the console's own append-only audit trail,
/// newest first, with an exclusive `before` seq cursor. Response:
/// `{"events":[{"seq":N,"ts":N,"user":"...","action":"...","session":"...","ok":bool,
/// "detail":{...}},...],"next_before":N|null}`. `next_before` is the seq to pass as
/// `before` for the next older page (or null when this page reached the oldest row).
fn handle_audit(
  state : ServerState,
  req : @moonback.Request,
) -> Result[ApiReply, ApiError] {
  let (limit, before) = match parse_audit_query(req) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let page = match @db.list_audit_events(state.config.home, limit, before) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let events : Array[@json.Json] = []
  for row in page.events {
    events.push(
      @json.Json::object({
        "seq": json_int64(row.seq),
        "ts": json_int64(row.ts),
        "user": @json.Json::string(row.user),
        "action": @json.Json::string(row.action),
        "session": @json.Json::string(row.session),
        "ok": @json.Json::boolean(row.ok),
        "detail": audit_detail_json(row.detail),
      }),
    )
  }
  let next_before : @json.Json = if page.has_more && page.events.length() > 0 {
    json_int64(page.events[page.events.length() - 1].seq)
  } else {
    @json.Json::null()
  }
  Ok(
    reply(
      200,
      @json.Json::object({
        "events": @json.Json::array(events),
        "next_before": next_before,
      }),
    ),
  )
}

// --- registry audit detail shapes --------------------------------------------------------
//
// Every detail is a JSON object string. These are the stable schema-v6 shapes (the read API
// returns them as objects under `detail`):
//
//   provider_create / provider_update / provider_delete   {"name":"<provider>"}
//     (POST /api/providers/{name}/default records provider_update with
//      {"name":"<provider>","source":"default"}; the session-scoped provider override keeps
//      the session id as its target and records {"provider":"<name>"|null} in detail)
//   mcp_server_create / mcp_server_delete                 {"name":"<server>"}
//   mcp_server_update (manual PUT)                        {"name":"<server>","source":"api"}
//   mcp_server_update (POST .../discover)                 {"name":"<server>","source":"discover","tools":N}
//     `tools` is the number of tools the probe listed and is omitted when discovery failed
//     before a tool count was known.
//   skill_import (success)                                {"skills":["<name>",...],"commit":"<40-hex>"}
//   skill_import (failed before a skill list)             {"source_url":"<validated-url>"}
//   skill_update                                          {"name":"<skill>","enabled":true|false}
//   skill_delete                                          {"name":"<skill>"}
//   secret_set / secret_delete (known id)                 {"id":"<sec_...>","kind":"<kind>","label":"<label>"}
//   secret_delete (unknown/invalid id or unreadable row)   {"id":"<sec_...>|not-an-id"}
//   secret_set (secret-id allocation failed)               {"id":"","kind":"<kind>","label":"<label>"}
//   toolhost_start / toolhost_stop / toolhost_restart     {"action":"start|stop|restart","mode":"managed|external","status":"<status>"}
//
// Secret values, bearer tokens and provider/MCP credential values never enter a detail.

///|
/// `{"name":"<provider>","source":"default"}` for `POST /api/providers/{name}/default`, so a
/// default change is distinguishable from a manual `PUT /api/providers/{name}`.
fn audit_detail_provider_default(name : String) -> String {
  @json.Json::object({
    "name": @json.Json::string(name),
    "source": @json.Json::string("default"),
  }).stringify()
}

///|
/// `{"provider":"<name>"|null}` for a session-scoped provider override
/// (`PUT /api/sessions/{id}/provider`); the session id stays the audit `session` target.
fn audit_detail_provider_override(provider : String?) -> String {
  @json.Json::object({
    "provider": match provider {
      Some(name) => @json.Json::string(name)
      None => @json.Json::null()
    },
  }).stringify()
}

///|
/// `{"name":"<name>"}` for provider/MCP server/skill targets.
fn audit_detail_name(name : String) -> String {
  @json.Json::object({ "name": @json.Json::string(name) }).stringify()
}

///|
/// `{"name":"<skill>","enabled":true|false}` for `PUT /api/skills/{name}`.
fn audit_detail_skill_update(name : String, enabled : Bool) -> String {
  @json.Json::object({
    "name": @json.Json::string(name),
    "enabled": @json.Json::boolean(enabled),
  }).stringify()
}

///|
/// `{"name":"<server>","source":"api"}` for a manual `PUT /api/mcp-servers/{name}`.
fn audit_detail_mcp_update_manual(name : String) -> String {
  @json.Json::object({
    "name": @json.Json::string(name),
    "source": @json.Json::string("api"),
  }).stringify()
}

///|
/// `{"name":"<server>","source":"discover","tools":N}` for MCP discovery, with `tools`
/// omitted when the probe failed before listing tools.
fn audit_detail_mcp_discover(name : String, tools : Int32?) -> String {
  let fields : Map[String, @json.Json] = {
    "name": @json.Json::string(name),
    "source": @json.Json::string("discover"),
  }
  match tools {
    Some(count) => fields["tools"] = json_int(count)
    None => ()
  }
  @json.Json::object(fields).stringify()
}

///|
/// `{"id":"<sec_...>","kind":"<kind>","label":"<label>"}` for a secret target. The value is
/// never available here and never included.
fn audit_detail_secret(id : String, kind : String, label : String) -> String {
  @json.Json::object({
    "id": @json.Json::string(id),
    "kind": @json.Json::string(kind),
    "label": @json.Json::string(label),
  }).stringify()
}

///|
/// `{"id":"<sec_...>"}` when only the secret id is known (for example cleanup of a row that
/// could no longer be read).
fn audit_detail_secret_id(id : String) -> String {
  @json.Json::object({ "id": @json.Json::string(id) }).stringify()
}

///|
/// `{"skills":["<name>",...],"commit":"<40-hex>"}` for a successful skill import.
fn audit_detail_skill_import(names : Array[String], commit : String) -> String {
  @json.Json::object({
    "skills": json_string_array(names),
    "commit": @json.Json::string(commit),
  }).stringify()
}

///|
/// `{"source_url":"<url>"}` for a skill import that failed before producing any skill; the
/// URL has already passed `validate_git_url` (which refuses userinfo/credentials).
fn audit_detail_skill_import_failed(url : String) -> String {
  @json.Json::object({ "source_url": @json.Json::string(url) }).stringify()
}

///|
/// `{"action":"start|stop|restart","mode":"managed|external","status":"<status>"}` for a
/// toolhost lifecycle action.
fn audit_detail_toolhost(
  action : String,
  mode : String,
  status : String,
) -> String {
  @json.Json::object({
    "action": @json.Json::string(action),
    "mode": @json.Json::string(mode),
    "status": @json.Json::string(status),
  }).stringify()
}
