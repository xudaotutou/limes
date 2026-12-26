///|
/// Human-file metadata (P1a, ADR 0031): the `human_files` rows in `<home>/console.db`,
/// mapped to repository records. The file bytes stay on the human channel under
/// `<home>/human/<session>/files/` and are written by `console/launcher/human_files.mbt`;
/// this module only opens the control DB and runs the SQL adapter's reads/insert.
///
/// Raw SQL adapter errors are returned unchanged (the launcher adds its context prefix and
/// maps a `UNIQUE constraint failed` insert error to its duplicate-file conflict).

///|
/// One file a person attached to a running session's human channel. `name` is the
/// normalized relative name under `<home>/human/<session>/files/` (the agent reads it at
/// `/human/files/<name>`); `session` is the owning session id.
pub(all) struct HumanFileRecord {
  id : String
  session : String
  name : String
  bytes : Int64
  sha256 : String
  created_at : Int64
}

///|
fn human_file_record_from_row(row : @db.HumanFileRow) -> HumanFileRecord {
  {
    id: row.id,
    session: row.session,
    name: row.name,
    bytes: row.bytes,
    sha256: row.sha256,
    created_at: row.created_at,
  }
}

///|
/// A session's human files in insertion order (`[]` when it has none).
pub fn list_human_files(
  home : String,
  session : String,
) -> Result[Array[HumanFileRecord], String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_human_files(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let records : Array[HumanFileRecord] = []
  for row in rows {
    records.push(human_file_record_from_row(row))
  }
  Ok(records)
}

///|
/// Insert one human file row. A duplicate `id` or a duplicate `(session, name)` is rejected
/// by the table's constraints and returned as the SQL adapter's error.
pub fn insert_human_file(
  home : String,
  record : HumanFileRecord,
) -> Result[Unit, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let row : @db.HumanFileRow = {
    id: record.id,
    session: record.session,
    name: record.name,
    bytes: record.bytes,
    sha256: record.sha256,
    created_at: record.created_at,
  }
  db.insert_human_file(row)
}
