///|
/// Project records API (P1b): persistent `{name, repo_url, ref, instructions}` records a
/// session can be created from. Projects live in the `projects` table of
/// `<home>/console.db`; deleting a project never touches existing sessions, seeds or
/// launch records.
///
/// Routes: `GET,POST /api/projects` and `GET,PUT,DELETE /api/projects/{id}` (exact).
/// Audit rule: reads are unaudited; create/update/delete are audited as
/// `project_create`/`project_update`/`project_delete` with `ok = true` on success and
/// `ok = false` for a store operation that fails after validation (including
/// update/delete of a missing id). Body/validation failures and malformed ids are refused
/// before the store action and are not audited. The audit row's `session` column carries
/// the project id.

///|
const PROJECT_ID_PREFIX : String = "prj_"

///|
const MAX_PROJECT_NAME_BYTES : Int32 = 100

///|
const MAX_PROJECT_INSTRUCTIONS_BYTES : Int32 = 16384

///|
const PROJECT_BODY_PREFIX : String = "body must be a JSON object with a \"name\" string and a \"repo_url\" string"

///|
fn project_json(project : @db.ProjectRow) -> @json.Json {
  Json::object({
    "id": Json::string(project.id),
    "name": Json::string(project.name),
    "repo_url": Json::string(project.repo_url),
    "ref": json_opt_string(project.ref),
    "instructions": Json::string(project.instructions),
    "created_at": json_int64(project.created_at),
    "updated_at": json_int64(project.updated_at),
  })
}

///|
fn open_projects_db(
  home : String,
  what : String,
) -> Result[@db.ControlDb, String] {
  match @db.open_control_db(home) {
    Ok(value) => Ok(value)
    Err(error) => Err(what + ": " + error)
  }
}

///|
/// Parse and validate one project create/replace body. `ref` is trimmed and validated as
/// an optional git ref; `instructions` is kept verbatim (only the byte cap applies).
async fn parse_project_body(
  req : @moonback.Request,
) -> Result[(String, String, String?, String), ApiError] {
  let raw = match read_json_body(req, PROJECT_BODY_PREFIX) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let fields = match raw {
    @json.Json::Object(fields) => fields
    _ =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
  let raw_name = match fields.get("name") {
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: name: invalid type, expected a string",
        ),
      )
    None =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: missing field `name`",
        ),
      )
  }
  let raw_url = match fields.get("repo_url") {
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: repo_url: invalid type, expected a string",
        ),
      )
    None =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: missing field `repo_url`",
        ),
      )
  }
  let raw_ref : String? = match fields.get("ref") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => Some(value)
    Some(_) =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: ref: invalid type, expected a string",
        ),
      )
  }
  let instructions = match fields.get("instructions") {
    None | Some(@json.Json::Null) => ""
    Some(@json.Json::String(value)) => value
    Some(_) =>
      return Err(
        api_reject(
          PROJECT_BODY_PREFIX,
          "Failed to deserialize the JSON body into the target type: instructions: invalid type, expected a string",
        ),
      )
  }
  let name = @core.trim_whitespace(raw_name)
  if name.length() == 0 {
    return Err(api_error(400, "project name is required"))
  }
  if byte_len(name) > MAX_PROJECT_NAME_BYTES {
    return Err(
      api_error(
        400,
        "project name is too long (" +
        byte_len(name).to_string() +
        " bytes; at most " +
        MAX_PROJECT_NAME_BYTES.to_string() +
        " bytes)",
      ),
    )
  }
  if has_control_chars(name) {
    return Err(
      api_error(400, "project name must not contain control characters"),
    )
  }
  let repo_url = match @launcher.validate_git_url(raw_url) {
    Ok(value) => value
    Err(error) => return Err(api_error(400, error))
  }
  let ref : String? = match raw_ref {
    Some(value) =>
      match @launcher.validate_git_ref(value) {
        Ok(normalized) => normalized
        Err(error) => return Err(api_error(400, error))
      }
    None => None
  }
  if byte_len(instructions) > MAX_PROJECT_INSTRUCTIONS_BYTES {
    return Err(
      api_error(
        400,
        "project instructions are too long (" +
        byte_len(instructions).to_string() +
        " bytes; at most " +
        MAX_PROJECT_INSTRUCTIONS_BYTES.to_string() +
        " bytes)",
      ),
    )
  }
  Ok((name, repo_url, ref, instructions))
}

///|
/// `GET /api/projects` — every project, newest first (`created_at DESC, id ASC`).
async fn handle_projects_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let db = match open_projects_db(home, "could not read projects") {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let projects = match db.list_projects() {
    Ok(value) => value
    Err(error) => {
      db.close()
      return Err(api_error(500, "could not read projects: " + error))
    }
  }
  db.close()
  let items : Array[@json.Json] = []
  for project in projects {
    items.push(project_json(project))
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({ "projects": Json::array(items) }),
  )
  Ok(())
}

///|
/// `POST /api/projects` — create one project: `{name, repo_url, ref?, instructions?}`.
/// Returns 201 `{"project": {...}}`. Audited as `project_create` (true on success, false
/// when the insert fails after validation).
async fn handle_project_create(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
) -> Result[Unit, ApiError] {
  let (name, repo_url, ref, instructions) = match parse_project_body(req) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let now = @launcher.now_seconds()
  let id = @launcher.random_id(PROJECT_ID_PREFIX)
  let row : @db.ProjectRow = {
    id,
    name,
    repo_url,
    ref,
    instructions,
    created_at: now,
    updated_at: now,
  }
  let db = match open_projects_db(home, "could not create the project") {
    Ok(value) => value
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_CREATE, id, false)
      return Err(api_error(500, error))
    }
  }
  let inserted = db.insert_project(row)
  db.close()
  match inserted {
    Ok(_) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_CREATE, id, true)
      send_json_value(
        req,
        res,
        201,
        Json::object({ "project": project_json(row) }),
      )
      Ok(())
    }
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_CREATE, id, false)
      Err(api_error(500, "could not create the project: " + error))
    }
  }
}

///|
/// `GET /api/projects/{id}` — one project, or 404 `no project with id "<id>"`.
async fn handle_project_get(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  id : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let db = match open_projects_db(home, "could not read project") {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  let project = match db.get_project(id) {
    Ok(value) => value
    Err(error) => {
      db.close()
      return Err(api_error(500, "could not read project: " + error))
    }
  }
  db.close()
  match project {
    Some(project) => {
      send_json_value(
        req,
        res,
        200,
        Json::object({ "project": project_json(project) }),
      )
      Ok(())
    }
    None => Err(api_error(404, "no project with id " + rust_quote(id)))
  }
}

///|
/// `PUT /api/projects/{id}` — replace one project's mutable fields (full replace with the
/// same body as create). Returns 200 `{"project": {...}}`; a missing id is 404. Audited
/// as `project_update` (true on success, false when the id is missing or the update
/// fails after validation).
async fn handle_project_update(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  let (name, repo_url, ref, instructions) = match parse_project_body(req) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let db = match open_projects_db(home, "could not update the project") {
    Ok(value) => value
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_UPDATE, id, false)
      return Err(api_error(500, error))
    }
  }
  let existing = match db.get_project(id) {
    Ok(value) => value
    Err(error) => {
      db.close()
      @core.record(home, identity.user, @core.ACTION_PROJECT_UPDATE, id, false)
      return Err(api_error(500, "could not update the project: " + error))
    }
  }
  match existing {
    None => {
      db.close()
      @core.record(home, identity.user, @core.ACTION_PROJECT_UPDATE, id, false)
      Err(api_error(404, "no project with id " + rust_quote(id)))
    }
    Some(current) => {
      let now = @launcher.now_seconds()
      let row : @db.ProjectRow = {
        id,
        name,
        repo_url,
        ref,
        instructions,
        created_at: current.created_at,
        updated_at: now,
      }
      let updated = db.update_project(row)
      db.close()
      match updated {
        Ok(project) => {
          @core.record(
            home,
            identity.user,
            @core.ACTION_PROJECT_UPDATE,
            id,
            true,
          )
          send_json_value(
            req,
            res,
            200,
            Json::object({ "project": project_json(project) }),
          )
          Ok(())
        }
        Err(error) => {
          @core.record(
            home,
            identity.user,
            @core.ACTION_PROJECT_UPDATE,
            id,
            false,
          )
          Err(api_error(500, "could not update the project: " + error))
        }
      }
    }
  }
}

///|
/// `DELETE /api/projects/{id}` — delete one project (204); a missing id is 404. Existing
/// sessions, seeds and launch records are untouched. Audited as `project_delete` (true on
/// success, false when the id is missing or the delete fails).
async fn handle_project_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  identity : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let db = match open_projects_db(home, "could not delete the project") {
    Ok(value) => value
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_DELETE, id, false)
      return Err(api_error(500, error))
    }
  }
  let deleted = db.delete_project(id)
  db.close()
  match deleted {
    Ok(true) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_DELETE, id, true)
      send_no_content(req, res)
      Ok(())
    }
    Ok(false) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_DELETE, id, false)
      Err(api_error(404, "no project with id " + rust_quote(id)))
    }
    Err(error) => {
      @core.record(home, identity.user, @core.ACTION_PROJECT_DELETE, id, false)
      Err(api_error(500, "could not delete the project: " + error))
    }
  }
}

///|
/// Load one project for `POST /api/sessions` validation/materialization. Returns `None`
/// for an unknown id; a DB error is a 500.
fn load_project(home : String, id : String) -> Result[@db.ProjectRow?, String] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => return Err("could not read project: " + error)
  }
  let row = db.get_project(id)
  db.close()
  row
}
