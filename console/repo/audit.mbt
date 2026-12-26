///|
/// Console audit persistence (ADR 0032, ADR 0036, ADR 0037): the append-only
/// `console_audit` table in `<home>/console.db` and the store path used in best-effort
/// warning text.
///
/// `console/core/audit.mbt` owns the audit vocabulary, entry shape and best-effort policy
/// but imports no SQLite adapter. The server composition root installs the
/// `@core.ConsoleAuditSink` returned by `audit_sink()`, and the audit read API calls
/// `list_audit_events`. Rows are mapped to repository records; the schema-v6 `detail`
/// string stays raw and is decoded by the server.

///|
/// One row of the console's own append-only audit trail. `detail` is the JSON object string
/// written for a registry action (schema v6), or `""` for legacy/other rows.
pub(all) struct AuditEventRecord {
  seq : Int64
  ts : Int64
  user : String
  action : String
  session : String
  ok : Bool
  detail : String
}

///|
/// One newest-first page of audit rows: `events` in `seq DESC` order and `has_more` true
/// when at least one older row exists past the page.
pub(all) struct AuditPageRecord {
  events : Array[AuditEventRecord]
  has_more : Bool
}

///|
fn audit_event_record_from_row(row : @db.AuditRow) -> AuditEventRecord {
  {
    seq: row.seq,
    ts: row.ts,
    user: row.user,
    action: row.action,
    session: row.session,
    ok: row.ok,
    detail: row.detail,
  }
}

///|
/// The control-plane database path for a state root: `<home>/console.db`. Used only for
/// human-readable warning text (the store itself is opened by the repository functions).
pub fn control_db_path(home : String) -> String {
  @db.control_db_path(home)
}

///|
/// The SQLite-backed audit sink: one `append_audit` transaction per row (detail included),
/// with the store path used only for the best-effort warning text. Installed at composition
/// time by `console/server`; the core audit sink port stays unchanged.
pub fn audit_sink() -> @core.ConsoleAuditSink {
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
/// One newest-first page of audit rows (`seq DESC`): at most `limit` rows, and when `before`
/// is `Some(seq)` only rows with `seq < before` (exclusive cursor). `has_more` is exact
/// rather than inferred from a full page. `limit` must be positive; the HTTP handler
/// validates/clamps the query parameter first. Raw SQL adapter errors are returned
/// unchanged (the server renders them as a 500).
pub fn list_audit_events(
  home : String,
  limit : Int32,
  before : Int64?,
) -> Result[AuditPageRecord, String] {
  match @db.list_audit_events(home, limit, before) {
    Ok(page) => {
      let events : Array[AuditEventRecord] = []
      for row in page.events {
        events.push(audit_event_record_from_row(row))
      }
      Ok({ events, has_more: page.has_more, })
    }
    Err(error) => Err(error)
  }
}
