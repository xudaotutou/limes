///|
/// Launch-record persistence (ADR 0032): the append-only `launches` table in
/// `<home>/console.db`.
///
/// The launcher owns the `LaunchRecord` shape, its JSON serialization and re-parsing;
/// this module only moves the JSON text to and from the SQL adapter's one-shot helpers and
/// returns the adapter's error messages unchanged. Existing rows are never rewritten: a
/// stop writes a new stop-marked copy, and readers take the newest row per session (or per
/// client request id).

///|
/// Append one serialized launch record to `launches`.
pub fn append_launch(
  home : String,
  record_json : String,
) -> Result[Unit, String] {
  @db.append_launch(home, record_json)
}

///|
/// A session's newest launch record (the JSON text), or `None` when this console never
/// recorded one for the session.
pub fn current_launch_json(
  home : String,
  session : String,
) -> Result[String?, String] {
  @db.current_launch_json(home, session)
}

///|
/// Every session's newest launch record, as JSON text lines in session order.
pub fn current_launches_json(home : String) -> Result[Array[String], String] {
  @db.current_launches_json(home)
}

///|
/// The newest launch record carrying a client request id, as JSON text, or `None`.
pub fn find_launch_json_by_request_id(
  home : String,
  request_id : String,
) -> Result[String?, String] {
  @db.find_launch_json_by_request_id(home, request_id)
}
