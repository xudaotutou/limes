///|
/// Project persistence (P1b, ADR 0031): persistent `{name, repo_url, ref, instructions}`
/// records a session can be created from, stored in the `projects` table of
/// `<home>/console.db`.
///
/// `console/server/projects.mbt` renders and validates the HTTP body and audits each
/// action; `console/launcher/git.mbt` reads one project to materialize a session from it.
/// This module only opens the control DB and runs the SQL adapter's CRUD, mapping rows to
/// `ProjectRecord`s. Raw SQL adapter errors are returned unchanged (the callers add their
/// own context prefix). Deleting a project never touches sessions, seeds or launch records.

///|
/// One persistent Project: a repository URL/ref plus person-authored instructions kept for
/// reuse by new sessions. `id` is `prj_<24hex>` by convention (the server allocates and
/// validates it); `ref` is optional (`None` = the repository's default branch).
pub(all) struct ProjectRecord {
  id : String
  name : String
  repo_url : String
  ref : String?
  instructions : String
  created_at : Int64
  updated_at : Int64
}

///|
fn project_record_from_row(row : @db.ProjectRow) -> ProjectRecord {
  {
    id: row.id,
    name: row.name,
    repo_url: row.repo_url,
    ref: row.ref,
    instructions: row.instructions,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
fn project_row_from_record(record : ProjectRecord) -> @db.ProjectRow {
  {
    id: record.id,
    name: record.name,
    repo_url: record.repo_url,
    ref: record.ref,
    instructions: record.instructions,
    created_at: record.created_at,
    updated_at: record.updated_at,
  }
}

///|
/// All projects, newest first: `created_at DESC, id ASC`.
pub fn list_projects(home : String) -> Result[Array[ProjectRecord], String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let rows = match db.list_projects() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let records : Array[ProjectRecord] = []
  for row in rows {
    records.push(project_record_from_row(row))
  }
  Ok(records)
}

///|
/// One project by id, or `None` when no project has that id.
pub fn get_project(
  home : String,
  id : String,
) -> Result[ProjectRecord?, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  match db.get_project(id) {
    Ok(Some(row)) => Ok(Some(project_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert one project. A duplicate `id` is rejected by the primary key; the SQL adapter
/// returns that error unchanged.
pub fn insert_project(
  home : String,
  record : ProjectRecord,
) -> Result[Unit, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  db.insert_project(project_row_from_record(record))
}

///|
/// Replace a project's mutable fields (`name`, `repo_url`, `ref`, `instructions`,
/// `updated_at`) and return the row as stored. `created_at` is preserved from the original
/// row. A missing project is an error, never an insert.
pub fn update_project(
  home : String,
  record : ProjectRecord,
) -> Result[ProjectRecord, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  match db.update_project(project_row_from_record(record)) {
    Ok(row) => Ok(project_record_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Delete a project by id. Returns `true` when a row was removed and `false` when the id
/// was already missing (not an error); sessions, seeds and `project_id` launch records are
/// untouched.
pub fn delete_project(home : String, id : String) -> Result[Bool, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  db.delete_project(id)
}
