///|
/// Derived-projection outbox read API and reconciler (ADR 0037 Phase 4a/4b).
///
/// `console.db` is the durable fact store; two derived projections are tracked by the
/// outbox: the MCP catalogs under `<home>/mcp/` (`refresh_mcp_catalogs`) and the tool active
/// directories under `<home>/tools/active/` (`sync_tool_active`). Explicit boundaries
/// enqueue one row per projection in the same transaction as the fact: MCP server and
/// toolhost mutations enqueue `refresh_mcp_catalogs`, while tool activation and revoke
/// enqueue both `refresh_mcp_catalogs` and `sync_tool_active`. The boundary handlers then
/// materialize the catalogs / sync the active directories and mark the rows done or failed.
/// This module exposes the facts (`GET /api/outbox`) and the strictly person-triggered
/// reconciler (`POST /api/outbox/reconcile`).
///
/// Freehand boundary: the reconciler is host-owned storage maintenance only. It writes the
/// derived MCP catalogs and the derived tool active directories (idempotent projections) and
/// never changes DB facts: MCP servers, tools, grants, toolhost rows, secrets or sessions;
/// it never launches or starts/stops a toolhost, never reads the host journal or checkpoint,
/// and never retries tasks, tool calls or LLM requests. It takes no model route or prompt,
/// records no audit action and adds no background loop. Authentication is the existing
/// person bearer token in `dispatch`. Output is facts only: row ids, statuses, attempts and
/// factual `last_error` texts.

///|
const OUTBOX_STATUS_DEFAULT : String = "open"

///|
const OUTBOX_STATUS_ALLOWED : String = "open, pending, failed, done, all"

///|
const OUTBOX_LIMIT_DEFAULT : Int32 = 50

///|
const OUTBOX_LIMIT_MAX : Int32 = 200

///|
const OUTBOX_RECONCILE_LIMIT_DEFAULT : Int32 = 20

///|
const OUTBOX_RECONCILE_LIMIT_MAX : Int32 = 100

///|
/// Parse and validate the `GET /api/outbox` `status` query parameter (last occurrence wins,
/// matching the console's other query parsers): absent -> `"open"`; one of `open`,
/// `pending`, `failed`, `done`, `all`; anything else is a 400 naming the rule.
fn parse_outbox_status(req : @moonback.Request) -> Result[String, ApiError] {
  let mut raw_status : String? = None
  for pair in req.query().iter() {
    let (name, value) = pair
    if name == "status" {
      raw_status = Some(value)
    }
  }
  match raw_status {
    None => Ok(OUTBOX_STATUS_DEFAULT)
    Some(raw) =>
      if raw == "open" ||
        raw == "pending" ||
        raw == "failed" ||
        raw == "done" ||
        raw == "all" {
        Ok(raw)
      } else {
        Err(
          api_error(
            400,
            "status must be one of " +
            OUTBOX_STATUS_ALLOWED +
            " (default " +
            OUTBOX_STATUS_DEFAULT +
            "), got " +
            rust_quote(raw),
          ),
        )
      }
  }
}

///|
/// Parse and validate a `limit` query parameter (last occurrence wins): absent -> `default`;
/// a positive decimal integer, clamped to `max`; `0`, negatives, non-digits and empty values
/// are a 400 naming the default and maximum. Mirrors `GET /api/audit`.
fn parse_outbox_limit(
  req : @moonback.Request,
  default : Int32,
  max : Int32,
) -> Result[Int32, ApiError] {
  let mut raw_limit : String? = None
  for pair in req.query().iter() {
    let (name, value) = pair
    if name == "limit" {
      raw_limit = Some(value)
    }
  }
  match raw_limit {
    None => Ok(default)
    Some(raw) =>
      match parse_u64(raw) {
        Some(value) if value == 0UL =>
          Err(
            api_error(
              400,
              "limit must be a positive integer (default " +
              default.to_string() +
              ", max " +
              max.to_string() +
              "), got " +
              rust_quote(raw),
            ),
          )
        Some(value) if value > max.to_uint64() => Ok(max)
        Some(value) => Ok(value.to_int())
        None =>
          Err(
            api_error(
              400,
              "limit must be a positive integer (default " +
              default.to_string() +
              ", max " +
              max.to_string() +
              "), got " +
              rust_quote(raw),
            ),
          )
      }
  }
}

///|
/// Decode one stored `detail_json` string into the JSON object returned by
/// `GET /api/outbox`. Empty, malformed or non-object values become `{}` so the response
/// shape stays uniform. The value is host-written metadata and never carries a secret.
fn outbox_detail_json(raw : String) -> @json.Json {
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
/// The `summary` object shared by the GET and POST responses: lifetime counts per status.
fn outbox_summary_json(counts : @repo.OutboxCounts) -> @json.Json {
  @json.Json::object({
    "pending": json_int64(counts.pending),
    "failed": json_int64(counts.failed),
    "done": json_int64(counts.done),
  })
}

///|
/// One outbox row as the GET API returns it. `detail` is parsed from the stored JSON and
/// tolerant of empty/malformed values.
fn outbox_row_json(entry : @repo.OutboxEntry) -> @json.Json {
  @json.Json::object({
    "id": json_int64(entry.id),
    "created_at": json_int64(entry.created_at),
    "fact_kind": @json.Json::string(entry.fact_kind),
    "fact_id": @json.Json::string(entry.fact_id),
    "action": @json.Json::string(entry.action),
    "target": @json.Json::string(entry.target),
    "attempts": json_int64(entry.attempts),
    "status": @json.Json::string(entry.status),
    "last_error": @json.Json::string(entry.last_error),
    "detail": outbox_detail_json(entry.detail_json),
  })
}

///|
/// `GET,HEAD /api/outbox?status=...&limit=...` — the derived-projection outbox facts,
/// newest first. `status` defaults to `open` and may be `open`, `pending`, `failed`, `done`
/// or `all`; `limit` defaults to 50 and clamps to 200. Response:
/// `{"summary":{"pending":N,"failed":N,"done":N},"status":"...","limit":N,"rows":[...]}`.
/// The summary always covers every status, regardless of the page filter.
fn handle_outbox(
  state : ServerState,
  req : @moonback.Request,
) -> Result[ApiReply, ApiError] {
  let status = match parse_outbox_status(req) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let limit = match
    parse_outbox_limit(req, OUTBOX_LIMIT_DEFAULT, OUTBOX_LIMIT_MAX) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let counts = match @repo.outbox_counts(state.config.home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let entries = match @repo.list_outbox(state.config.home, status, limit) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let rows : Array[@json.Json] = []
  for entry in entries {
    rows.push(outbox_row_json(entry))
  }
  Ok(
    reply(
      200,
      @json.Json::object({
        "summary": outbox_summary_json(counts),
        "status": @json.Json::string(status),
        "limit": json_int(limit),
        "rows": @json.Json::array(rows),
      }),
    ),
  )
}

///|
/// The factual error recorded for an outbox row whose action has no reconciler handler.
fn outbox_unknown_action_error(action : String) -> String {
  "no reconciler handler for outbox action " + rust_quote(action)
}

///|
/// Per-row reconciler result before JSON projection; kept as data so results can be
/// returned in id order even when rows are processed in per-action groups.
priv struct OutboxReconcileRow {
  id : Int64
  action : String
  fact_kind : String
  fact_id : String
  status : String
  last_error : String
}

///|
fn outbox_reconcile_row(
  entry : @repo.OutboxEntry,
  status : String,
  last_error : String,
) -> OutboxReconcileRow {
  {
    id: entry.id,
    action: entry.action,
    fact_kind: entry.fact_kind,
    fact_id: entry.fact_id,
    status,
    last_error,
  }
}

///|
fn outbox_reconcile_row_json(row : OutboxReconcileRow) -> @json.Json {
  @json.Json::object({
    "id": json_int64(row.id),
    "action": @json.Json::string(row.action),
    "fact_kind": @json.Json::string(row.fact_kind),
    "fact_id": @json.Json::string(row.fact_id),
    "status": @json.Json::string(row.status),
    "last_error": @json.Json::string(row.last_error),
  })
}

///|
/// Reconcile up to `limit` open outbox rows: list them in id order, group by action, run
/// the one handler per action once per batch (in first-appearance order):
///   - `refresh_mcp_catalogs` loads the effective control and materializes the MCP catalogs;
///   - `sync_tool_active` loads the DB active tools and syncs the derived
///     `<home>/tools/active/` directories (no DB writes, no toolhost start/stop, no audit);
///   - unknown actions are marked failed with a factual error.
/// Every row is marked done or failed by id (only the group's ids). Returns a 500
/// `ApiError` when an **outbox-table** read, mark or summary fails; a failed effective-
/// control load, catalog materialization, active-tool load/sync or unknown action is
/// recorded as a failed fact (200 with `failed` rows and their `last_error`), not a 500.
///
/// State handling for `refresh_mcp_catalogs`: a successful materialization updates
/// `state.mcp` and `state.mcp_signature`; a failed materialization keeps the last good
/// state (and does not advance the signature) so a later explicit boundary retries.
/// `sync_tool_active` does not mutate server state; it derives the desired active set from
/// `console.db` on each run and runs its load+sync+group-mark sequence under
/// `tool_active_lock` (shared with activation/revoke/startup sync), so a reconciler batch
/// cannot apply a stale snapshot after a newer commit or mark those newer rows done.
async fn reconcile_outbox(
  state : ServerState,
  limit : Int32,
) -> Result[ApiReply, ApiError] {
  let home = state.config.home
  let entries = match @repo.list_open_outbox(home, limit) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let groups : Map[String, Array[@repo.OutboxEntry]] = Map([])
  let actions : Array[String] = []
  for entry in entries {
    match groups.get(entry.action) {
      Some(existing) => existing.push(entry)
      None => {
        let list : Array[@repo.OutboxEntry] = [entry]
        groups[entry.action] = list
        actions.push(entry.action)
      }
    }
  }
  let results : Array[OutboxReconcileRow] = []
  for action in actions {
    let group : Array[@repo.OutboxEntry] = match groups.get(action) {
      Some(value) => value
      None => []
    }
    let ids : Array[Int64] = []
    for entry in group {
      ids.push(entry.id)
    }
    if action == @repo.outbox_action_refresh_mcp_catalogs {
      match load_effective_mcp_control(state) {
        Err(error) => {
          match @repo.mark_outbox_failed(home, ids, error) {
            Ok(_) => ()
            Err(mark_error) => return Err(api_error(500, mark_error))
          }
          for entry in group {
            results.push(outbox_reconcile_row(entry, "failed", error))
          }
        }
        Ok(effective) =>
          match materialize_mcp_catalogs(state, effective) {
            Ok(_) => {
              state.mcp = effective
              state.mcp_signature = Some(mcp_control_signature(effective))
              match @repo.mark_outbox_done(home, ids) {
                Ok(_) => ()
                Err(mark_error) => return Err(api_error(500, mark_error))
              }
              for entry in group {
                results.push(outbox_reconcile_row(entry, "done", ""))
              }
            }
            Err(error) => {
              match @repo.mark_outbox_failed(home, ids, error) {
                Ok(_) => ()
                Err(mark_error) => return Err(api_error(500, mark_error))
              }
              for entry in group {
                results.push(outbox_reconcile_row(entry, "failed", error))
              }
            }
          }
      }
    } else if action == @repo.outbox_action_sync_tool_active {
      // Tool active-directory projection: load the desired active tools from the DB,
      // sync the derived directories, then mark only this group's rows. The whole
      // load+sync+mark sequence runs under `tool_active_lock` so a DB active-tool snapshot
      // taken here cannot overwrite a newer activation/revoke commit, and startup/revoke
      // cannot interleave. A load/sync failure is a failed fact with its factual error
      // (200); only outbox marks can be 500.
      tool_active_lock.acquire()
      defer tool_active_lock.release()
      match sync_tool_active_dirs(state) {
        Ok(_) => {
          match @repo.mark_outbox_done(home, ids) {
            Ok(_) => ()
            Err(mark_error) => return Err(api_error(500, mark_error))
          }
          for entry in group {
            results.push(outbox_reconcile_row(entry, "done", ""))
          }
        }
        Err(error) => {
          match @repo.mark_outbox_failed(home, ids, error) {
            Ok(_) => ()
            Err(mark_error) => return Err(api_error(500, mark_error))
          }
          for entry in group {
            results.push(outbox_reconcile_row(entry, "failed", error))
          }
        }
      }
    } else {
      let error = outbox_unknown_action_error(action)
      match @repo.mark_outbox_failed(home, ids, error) {
        Ok(_) => ()
        Err(mark_error) => return Err(api_error(500, mark_error))
      }
      for entry in group {
        results.push(outbox_reconcile_row(entry, "failed", error))
      }
    }
  }
  results.sort_by(fn(left, right) {
    if left.id < right.id {
      -1
    } else if left.id > right.id {
      1
    } else {
      0
    }
  })
  let mut done : Int32 = 0
  let mut failed : Int32 = 0
  let results_json : Array[@json.Json] = []
  for row in results {
    if row.status == "done" {
      done += 1
    } else {
      failed += 1
    }
    results_json.push(outbox_reconcile_row_json(row))
  }
  let counts = match @repo.outbox_counts(home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  Ok(
    reply(
      200,
      @json.Json::object({
        "processed": json_int(results.length()),
        "done": json_int(done),
        "failed": json_int(failed),
        "summary": outbox_summary_json(counts),
        "results": @json.Json::array(results_json),
      }),
    ),
  )
}

///|
/// `POST /api/outbox/reconcile?limit=N` — reconcile a bounded batch of open outbox rows.
/// `limit` defaults to 20 and clamps to 100; invalid values are 400. No request body is
/// required and any body is ignored. Response is 200 facts:
/// `{"processed":N,"done":N,"failed":N,"summary":{...},"results":[...]}` even when some
/// rows failed; DB list/mark/summary errors are 500.
async fn handle_outbox_reconcile(
  state : ServerState,
  req : @moonback.Request,
) -> Result[ApiReply, ApiError] {
  let limit = match
    parse_outbox_limit(
      req,
      OUTBOX_RECONCILE_LIMIT_DEFAULT,
      OUTBOX_RECONCILE_LIMIT_MAX,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  reconcile_outbox(state, limit)
}

///|
/// Startup report for unresolved derived-projection outbox rows. Warning only when
/// `pending + failed > 0`; the report itself never retries or reconciles anything —
/// reconciliation is strictly the person-triggered `POST /api/outbox/reconcile`. The
/// startup explicit boundaries (active-directory sync and MCP catalog refresh) may already
/// have resolved or failed rows before this report reads the summary.
fn report_outbox_startup(state : ServerState) -> Unit {
  match @repo.outbox_counts(state.config.home) {
    Ok(counts) => {
      let open = counts.pending + counts.failed
      if open > 0L {
        eprintln(
          "limes-console: warning: " +
          open.to_string() +
          " derived-projection outbox row(s) need reconciliation (pending " +
          counts.pending.to_string() +
          ", failed " +
          counts.failed.to_string() +
          "); POST /api/outbox/reconcile retries host-owned projection writes (MCP catalogs, tool active dirs)",
        )
      }
    }
    Err(error) =>
      eprintln(
        "limes-console: warning: could not read the outbox summary: " + error,
      )
  }
}
