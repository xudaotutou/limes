///|
/// ADR 0037 Phase 4 transactional outbox (schema v7): derived-projection work rows written
/// in the SAME SQLite transaction as the registry/tool fact they describe, and consumed by
/// the explicit reconciler.
///
/// The outbox is a durable to-do list for host-owned derived files and tracks two derived
/// projections:
///   - the per-session MCP catalogs under `<home>/mcp/catalogs/` (`refresh_mcp_catalogs`),
///     enqueued by the six MCP/tool/toolhost mutations (`upsert_mcp_server`,
///     `delete_mcp_server`, `set_mcp_server_allowlist`, `activate_tool`, `revoke_tool`,
///     `save_toolhost`); and
///   - the tool active directories under `<home>/tools/active/` (`sync_tool_active`),
///     enqueued by `activate_tool` and `revoke_tool`.
///
/// A mutation enqueues its row(s) when its fact is written/deleted: the MCP/toolhost
/// mutations enqueue one `refresh_mcp_catalogs` row, while `activate_tool` and `revoke_tool`
/// enqueue two rows each in one transaction (`refresh_mcp_catalogs` first, then
/// `sync_tool_active`, so the refresh row has the lower id). Upserts, allowlist re-sets and
/// toolhost saves enqueue conservatively even when the stored values are unchanged
/// (idempotent materialization), while a missing delete or a rolled-back transaction leaves
/// no row. Only these two actions are produced by the console; unknown or reserved actions
/// are not enqueued here. The row carries the fact's kind/id, the action and target, and a
/// small fixed `detail_json` reason object. It never carries a secret, credential, value or
/// argv; `last_error` is bounded factual error text and may name the failed catalog or
/// active-directory path (person-token API/console log only), never a secret value. Enqueue
/// runs inside the mutation's transaction, so a failed outbox insert rolls the fact back and
/// a failed fact write leaves no row behind; when a mutation enqueues two rows, failure of
/// either insert rolls the fact and both rows back.
///
/// `status` is `pending`, `done` or `failed`. `attempts` counts marks (every done/failed mark
/// increments it), `last_error` is cleared on done and holds the bounded failure text on
/// failed. Rows are never deleted here; the explicit reconciler marks them. There is no
/// task/model policy, retry loop or file I/O in this adapter.
///
/// All public entry points are home-based: they open (and if needed create/migrate)
/// `<home>/console.db`, run the read or update, and close it.

///|
let outbox_columns_sql : String = "id, created_at, fact_kind, fact_id, action, target, attempts, status, last_error, detail_json"

///|
/// Action that requests a refresh of the derived MCP catalogs; exported for the repository
/// (and through it the server reconciler).
pub let outbox_action_refresh_mcp_catalogs : String = "refresh_mcp_catalogs"

///|
/// Target of the derived MCP catalogs (`<home>/mcp/catalogs/`).
pub let outbox_target_mcp_catalogs : String = "mcp/catalogs"

///|
/// Action that requests a sync of the derived tool active directories; exported for the
/// repository (and through it the server reconciler).
pub let outbox_action_sync_tool_active : String = "sync_tool_active"

///|
/// Target of the derived tool active directories (`<home>/tools/active/`).
pub let outbox_target_tool_active : String = "tools/active"

///|
/// The fact kinds the outbox tracks: each changed person-managed MCP server (`mcp_server`,
/// id = server name), tool (`tool`, id = tool id; `activate_tool`/`revoke_tool` enqueue one
/// row per derived projection) or toolhost singleton (`toolhost`, id = `"singleton"`).
let outbox_fact_kind_mcp_server : String = "mcp_server"

///|
/// Fact kind for tool fact changes.
let outbox_fact_kind_tool : String = "tool"

///|
/// Fact kind for the toolhost singleton.
let outbox_fact_kind_toolhost : String = "toolhost"

///|
/// One transactional-outbox row. `fact_kind`/`fact_id` name the control-plane fact that
/// changed; `action`/`target` say what derived projection must be refreshed; `attempts` is
/// the number of done/failed marks so far; `status` is `pending`, `done` or `failed`;
/// `last_error` is the bounded failure text (`""` while pending or after done);
/// `detail_json` is the fixed reason object (`{"reason":"<mutation>"}`).
pub(all) struct OutboxRow {
  id : Int64
  created_at : Int64
  fact_kind : String
  fact_id : String
  action : String
  target : String
  attempts : Int64
  status : String
  last_error : String
  detail_json : String
}

///|
/// How many outbox rows are pending, failed and done, counted in one read.
pub(all) struct OutboxCounts {
  pending : Int64
  failed : Int64
  done : Int64
}

///|
fn outbox_row_from_stmt(stmt : Stmt) -> OutboxRow {
  {
    id: column_int64(stmt, 0),
    created_at: column_int64(stmt, 1),
    fact_kind: column_text(stmt, 2),
    fact_id: column_text(stmt, 3),
    action: column_text(stmt, 4),
    target: column_text(stmt, 5),
    attempts: column_int64(stmt, 6),
    status: column_text(stmt, 7),
    last_error: column_text(stmt, 8),
    detail_json: column_text(stmt, 9),
  }
}

///|
/// The fixed, small `detail_json` object for one mutation reason. Reasons are code
/// identifiers, so no user content can reach this column.
fn outbox_detail_reason(reason : String) -> String {
  "{\"reason\":\"" + reason + "\"}"
}

///|
/// The current Unix time in whole seconds (`@env.now() / 1000`), used for facts that have no
/// timestamp of their own.
fn outbox_now_seconds() -> Int64 {
  (@env.now() / 1000).reinterpret_as_int64()
}

///|
/// Bound a failure message so a row stays small; it must already be free of secrets (the
/// caller records only factual errors). Truncation is by the string's code units (≤1000,
/// not a UTF-8 byte bound).
fn outbox_bounded_error(error : String) -> String {
  if error.length() <= 1000 {
    error
  } else {
    error[0:1000].to_owned()
  }
}

///|
/// Insert one pending outbox row on `conn`. The caller MUST call this inside the same
/// transaction as the fact mutation; any error is returned to the caller so the enclosing
/// transaction rolls back.
fn enqueue_outbox_conn(
  conn : @sqlite3.Connection,
  created_at : Int64,
  fact_kind : String,
  fact_id : String,
  action : String,
  target : String,
  reason : String,
) -> Result[Unit, String] {
  run_write(
    conn,
    "INSERT INTO outbox(created_at, fact_kind, fact_id, action, target, attempts, status, last_error, detail_json) VALUES (?, ?, ?, ?, ?, 0, 'pending', '', ?)",
    [
      Bind::Int(created_at),
      Bind::Text(fact_kind),
      Bind::Text(fact_id),
      Bind::Text(action),
      Bind::Text(target),
      Bind::Text(outbox_detail_reason(reason)),
    ],
  )
}

///|
/// Read outbox rows with a caller-supplied WHERE/ORDER/LIMIT tail (bind parameters first).
fn query_outbox_rows(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[OutboxRow], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[OutboxRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(outbox_row_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
/// Run one UPDATE and return the number of rows it changed (`SELECT changes()` on the same
/// connection). SQLite counts only rows matched by the UPDATE's WHERE clause, not trigger
/// side effects.
fn update_outbox_conn(
  conn : @sqlite3.Connection,
  prefix : String,
  sql : String,
  binds : Array[Bind],
) -> Result[Int32, String] {
  match run_write(conn, sql, binds) {
    Err(error) => return Err(prefix + error)
    Ok(_) => ()
  }
  match query_int_column(conn, "SELECT changes()", []) {
    Ok(values) =>
      if values.length() == 0 {
        Err(prefix + "SQLite reported no changed-row count")
      } else {
        Ok(values[0].to_int())
      }
    Err(error) => Err(prefix + error)
  }
}

///|
/// One page of outbox rows newest-first (`id DESC`).
///
/// `status` is one of:
///   - `"all"` — every row;
///   - `"open"` — `pending` or `failed` rows;
///   - `"pending"`, `"failed"`, `"done"` — exactly that state.
///
/// `limit` must be positive. Any other status or a non-positive limit is an error (the
/// repo/server validate the same way before calling).
pub fn list_outbox(
  home : String,
  status : String,
  limit : Int32,
) -> Result[Array[OutboxRow], String] {
  let prefix = "could not read outbox: "
  if limit <= 0 {
    return Err(prefix + "limit must be positive, got " + limit.to_string())
  }
  let filter = match status {
    "all" => ""
    "open" => " WHERE status IN ('pending','failed')"
    "pending" => " WHERE status = 'pending'"
    "failed" => " WHERE status = 'failed'"
    "done" => " WHERE status = 'done'"
    _ =>
      return Err(
        prefix +
        "status must be \"all\", \"open\", \"pending\", \"failed\" or \"done\", got \"" +
        status +
        "\"",
      )
  }
  with_control_db(home, prefix, conn => {
    match
      query_outbox_rows(
        conn,
        "SELECT " +
        outbox_columns_sql +
        " FROM outbox" +
        filter +
        " ORDER BY id DESC LIMIT ?",
        [Bind::Int(limit.to_int64())],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Open rows (`pending` + `failed`) oldest-first (`id ASC`), at most `limit`; the reconciler
/// drains the queue in enqueue order. `limit` must be positive.
pub fn list_open_outbox(
  home : String,
  limit : Int32,
) -> Result[Array[OutboxRow], String] {
  let prefix = "could not read outbox: "
  if limit <= 0 {
    return Err(prefix + "limit must be positive, got " + limit.to_string())
  }
  with_control_db(home, prefix, conn => {
    match
      query_outbox_rows(
        conn,
        "SELECT " +
        outbox_columns_sql +
        " FROM outbox WHERE status IN ('pending','failed') ORDER BY id ASC LIMIT ?",
        [Bind::Int(limit.to_int64())],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Count pending, failed and done rows in one read. Rows are never deleted, so the three
/// counts partition the table.
pub fn outbox_counts(home : String) -> Result[OutboxCounts, String] {
  let prefix = "could not read outbox: "
  with_control_db(home, prefix, conn => {
    let stmt = match
      prepare_stmt(conn, "SELECT status, COUNT(*) FROM outbox GROUP BY status") {
      Ok(value) => value
      Err(error) => return Err(prefix + error)
    }
    defer finalize_stmt(stmt)
    let mut pending = 0L
    let mut failed = 0L
    let mut done = 0L
    while true {
      match step_stmt(stmt) {
        Ok(true) => {
          let count = column_int64(stmt, 1)
          match column_text(stmt, 0) {
            "pending" => pending = count
            "failed" => failed = count
            "done" => done = count
            _ => ()
          }
        }
        Ok(false) => break
        Err(error) => return Err(prefix + error)
      }
    }
    Ok({ pending, failed, done, })
  })
}

///|
/// Count the non-done rows (`pending` or `failed`) for one action: the explicit-boundary
/// trigger for the server's derived-projection materialization (for `refresh_mcp_catalogs`,
/// an enqueued row forces an actual catalog write even when the effective control signature
/// is unchanged).
pub fn count_open_outbox_action(
  home : String,
  action : String,
) -> Result[Int64, String] {
  let prefix = "could not read outbox: "
  with_control_db(home, prefix, conn => {
    match
      query_int_column(
        conn,
        "SELECT COUNT(*) FROM outbox WHERE status != 'done' AND action = ?",
        [Bind::Text(action)],
      ) {
      Ok(values) => if values.length() == 0 { Ok(0L) } else { Ok(values[0]) }
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Mark every non-done row of `action` done: sets `status='done'`, clears `last_error` and
/// increments `attempts` by one; done rows are untouched. Returns the number of rows marked.
pub fn mark_open_outbox_done(
  home : String,
  action : String,
) -> Result[Int32, String] {
  let prefix = "could not mark outbox rows: "
  with_control_db(home, prefix, conn => {
    update_outbox_conn(
      conn,
      prefix,
      "UPDATE outbox SET status = 'done', attempts = attempts + 1, last_error = '' WHERE action = ? AND status != 'done'",
      [Bind::Text(action)],
    )
  })
}

///|
/// Mark every non-done row of `action` failed: sets `status='failed'`, records the bounded
/// `error` in `last_error` and increments `attempts` by one; done rows are untouched.
/// Returns the number of rows marked. `error` must be factual and free of secrets.
pub fn mark_open_outbox_failed(
  home : String,
  action : String,
  error : String,
) -> Result[Int32, String] {
  let prefix = "could not mark outbox rows: "
  let bounded = outbox_bounded_error(error)
  with_control_db(home, prefix, conn => {
    update_outbox_conn(
      conn,
      prefix,
      "UPDATE outbox SET status = 'failed', attempts = attempts + 1, last_error = ? WHERE action = ? AND status != 'done'",
      [Bind::Text(bounded), Bind::Text(action)],
    )
  })
}

///|
/// Mark exactly the listed `ids` done (only rows that are not already done): sets
/// `status='done'`, clears `last_error` and increments `attempts` by one. Unknown or
/// already-done ids are ignored; an empty `ids` array returns `0` without opening the DB.
pub fn mark_outbox_done(
  home : String,
  ids : Array[Int64],
) -> Result[Int32, String] {
  let prefix = "could not mark outbox rows: "
  if ids.length() == 0 {
    return Ok(0)
  }
  let placeholders = "?" + ", ?".repeat(ids.length() - 1)
  let binds : Array[Bind] = []
  for id in ids {
    binds.push(Bind::Int(id))
  }
  with_control_db(home, prefix, conn => {
    update_outbox_conn(
      conn,
      prefix,
      "UPDATE outbox SET status = 'done', attempts = attempts + 1, last_error = '' WHERE status != 'done' AND id IN (" +
      placeholders +
      ")",
      binds,
    )
  })
}

///|
/// Mark exactly the listed `ids` failed (only rows that are not already done): sets
/// `status='failed'`, records the bounded `error` in `last_error` and increments `attempts`
/// by one. Unknown or already-done ids are ignored; an empty `ids` array returns `0` without
/// opening the DB. `error` must be factual and free of secrets.
pub fn mark_outbox_failed(
  home : String,
  ids : Array[Int64],
  error : String,
) -> Result[Int32, String] {
  let prefix = "could not mark outbox rows: "
  if ids.length() == 0 {
    return Ok(0)
  }
  let bounded = outbox_bounded_error(error)
  let placeholders = "?" + ", ?".repeat(ids.length() - 1)
  let binds : Array[Bind] = [Bind::Text(bounded)]
  for id in ids {
    binds.push(Bind::Int(id))
  }
  with_control_db(home, prefix, conn => {
    update_outbox_conn(
      conn,
      prefix,
      "UPDATE outbox SET status = 'failed', attempts = attempts + 1, last_error = ? WHERE status != 'done' AND id IN (" +
      placeholders +
      ")",
      binds,
    )
  })
}
