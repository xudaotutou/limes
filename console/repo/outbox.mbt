///|
/// ADR 0037 Phase 4 transactional-outbox persistence: domain records and use cases over the
/// schema-v7 `outbox` table in `<home>/console.db`.
///
/// The outbox records derived-projection work enqueued in the same transaction as the
/// registry/tool fact it describes (see `console/db/outbox.mbt`) for two derived projections:
/// MCP catalogs (`refresh_mcp_catalogs`, enqueued by the six MCP/tool/toolhost mutations) and
/// tool active directories (`sync_tool_active`, enqueued by `activate_tool` and `revoke_tool`,
/// which enqueue both a catalog and a tool-active row in one transaction). This module maps
/// the SQL adapter's rows to repository records and exposes the explicit read/mark use cases
/// the server reconciler and API use: list newest-first by status, list open rows oldest-first,
/// count by state, count open rows for one action (the explicit-boundary force-write check),
/// and mark rows done/failed by open action or by id. It does no task/model policy, no
/// filesystem or network I/O and no secret access: it only records and transitions queue
/// facts. Marking is not retrying — the reconciler decides when to call these.
///
/// Rows carry a small fixed `detail_json` object and a bounded `last_error`; neither holds a
/// secret, credential, value, argv or user content. `last_error` is factual failure text and
/// may name the failed catalog or active-directory path; it is exposed only through the
/// person-token API and the console log, never through a model route, prompt or catalog.

///|
/// One transactional-outbox row in the repository's own vocabulary: the fact that changed
/// (`fact_kind`/`fact_id`), the derived projection to refresh (`action`/`target`), the
/// attempt count, `status` (`pending`, `done` or `failed`), `last_error` (empty while
/// pending or after done; bounded failure text after failed) and `detail_json` (raw
/// `{"reason":"<mutation>"}` object).
pub(all) struct OutboxEntry {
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
/// How many outbox rows are pending, failed and done.
pub(all) struct OutboxCounts {
  pending : Int64
  failed : Int64
  done : Int64
}

///|
/// The action that asks the reconciler to materialize the derived MCP catalogs.
pub let outbox_action_refresh_mcp_catalogs : String = "refresh_mcp_catalogs"

///|
/// The target of the derived MCP catalog projection (`<home>/mcp/catalogs/`).
pub let outbox_target_mcp_catalogs : String = "mcp/catalogs"

///|
/// The action that asks the reconciler to sync the derived tool active directories.
pub let outbox_action_sync_tool_active : String = "sync_tool_active"

///|
/// The target of the derived tool active-directory projection (`<home>/tools/active/`).
pub let outbox_target_tool_active : String = "tools/active"

///|
fn outbox_entry_from_row(row : @db.OutboxRow) -> OutboxEntry {
  {
    id: row.id,
    created_at: row.created_at,
    fact_kind: row.fact_kind,
    fact_id: row.fact_id,
    action: row.action,
    target: row.target,
    attempts: row.attempts,
    status: row.status,
    last_error: row.last_error,
    detail_json: row.detail_json,
  }
}

///|
/// One page of outbox rows newest-first (`id DESC`). `status` is `"all"`, `"open"` (pending
/// or failed), `"pending"`, `"failed"` or `"done"`; `limit` must be positive. The adapter
/// validates both and returns raw SQL errors unchanged.
pub fn list_outbox(
  home : String,
  status : String,
  limit : Int32,
) -> Result[Array[OutboxEntry], String] {
  match @db.list_outbox(home, status, limit) {
    Ok(rows) => {
      let entries : Array[OutboxEntry] = []
      for row in rows {
        entries.push(outbox_entry_from_row(row))
      }
      Ok(entries)
    }
    Err(error) => Err(error)
  }
}

///|
/// Open rows (`pending` + `failed`) oldest-first (`id ASC`), at most `limit`; `limit` must
/// be positive.
pub fn list_open_outbox(
  home : String,
  limit : Int32,
) -> Result[Array[OutboxEntry], String] {
  match @db.list_open_outbox(home, limit) {
    Ok(rows) => {
      let entries : Array[OutboxEntry] = []
      for row in rows {
        entries.push(outbox_entry_from_row(row))
      }
      Ok(entries)
    }
    Err(error) => Err(error)
  }
}

///|
/// Pending, failed and done row counts in one read.
pub fn outbox_counts(home : String) -> Result[OutboxCounts, String] {
  match @db.outbox_counts(home) {
    Ok(counts) =>
      Ok({ pending: counts.pending, failed: counts.failed, done: counts.done, })
    Err(error) => Err(error)
  }
}

///|
/// The number of non-done outbox rows for one action. The server uses this as the
/// explicit-boundary force-write check: a non-zero count means an enqueued fact change still
/// needs an actual materialization for that projection even when the effective control
/// signature is unchanged.
pub fn count_open_outbox_action(
  home : String,
  action : String,
) -> Result[Int64, String] {
  @db.count_open_outbox_action(home, action)
}

///|
/// Mark every non-done row of `action` done (`attempts += 1`, `last_error = ''`) and return
/// the number of rows marked. Done rows are untouched.
pub fn mark_open_outbox_done(
  home : String,
  action : String,
) -> Result[Int32, String] {
  @db.mark_open_outbox_done(home, action)
}

///|
/// Mark every non-done row of `action` failed (`attempts += 1`, bounded `error` recorded)
/// and return the number of rows marked. Done rows are untouched. `error` must be factual
/// and free of secrets.
pub fn mark_open_outbox_failed(
  home : String,
  action : String,
  error : String,
) -> Result[Int32, String] {
  @db.mark_open_outbox_failed(home, action, error)
}

///|
/// Mark exactly the listed `ids` done (`attempts += 1`, `last_error = ''`), leaving done and
/// unknown ids untouched; returns the number of rows marked. An empty `ids` array returns
/// `0`.
pub fn mark_outbox_done(
  home : String,
  ids : Array[Int64],
) -> Result[Int32, String] {
  @db.mark_outbox_done(home, ids)
}

///|
/// Mark exactly the listed `ids` failed (`attempts += 1`, bounded `error` recorded),
/// leaving done and unknown ids untouched; returns the number of rows marked. An empty
/// `ids` array returns `0`. `error` must be factual and free of secrets.
pub fn mark_outbox_failed(
  home : String,
  ids : Array[Int64],
  error : String,
) -> Result[Int32, String] {
  @db.mark_outbox_failed(home, ids, error)
}
