///|
/// Model-proposed tool persistence (ADR 0033 Phase 1): tools, builds, capability grants
/// and the append-only control-event log on schema v4+.
///
/// `console/server/tool_control.mbt` calls these functions instead of `console/db`
/// directly; this module maps the SQL adapter's rows to repository records and back. It does
/// no validation, audit recording, file materialization, spawn or policy decision — those
/// stay in the server handlers and `console/launcher` — and it never sees a secret value.
/// `GrantRecord` is the repository vocabulary for capability grants: writes go through
/// `activate_tool`/`revoke_tool` (the SQL adapter exposes no grant read yet).

// --- records ----------------------------------------------------------------------------

///|
/// One proposed/active/rejected/revoked tool. `manifest_json` is the exact manifest text and
/// `manifest_sha256` its digest; `wasm_sha256` is the artifact digest.
/// `requested_permissions` is canonical JSON. `session_id` is non-null iff `scope` is
/// `"session"` (also for rejected/revoked rows, which keep the proposing session).
pub(all) struct ToolRecord {
  id : String
  name : String
  version : String
  description : String
  manifest_json : String
  manifest_sha256 : String
  wasm_sha256 : String
  entry : String
  requested_permissions : String
  status : String
  scope : String
  session_id : String?
  created_by : String
  created_at : Int64
  activated_at : Int64?
  revoked_at : Int64?
}

///|
/// One build of a tool: source/wasm digests, the host-owned candidate directory relative
/// under `<home>/tools`, and the validation record.
pub(all) struct ToolBuildRecord {
  id : String
  tool_id : String
  session_id : String?
  source_sha256 : String
  wasm_sha256 : String
  artifact_dir : String
  validation_json : String
  validation_status : String
  created_at : Int64
}

///|
/// One capability grant for a tool. Phase 1 grants the requested capability set in full;
/// `grant_kind` is `"auto"` (empty-permission policy) or `"person"`, and `granted_by` is
/// `"auto"` or the person label. A grant is revoked (`revoked_at` set) when its tool is
/// revoked; at most one unrevoked grant exists per tool.
pub(all) struct GrantRecord {
  id : String
  tool_id : String
  capabilities_json : String
  granted_by : String
  grant_kind : String
  scope : String
  granted_at : Int64
  revoked_at : Int64?
}

///|
/// One append-only control event. `seq` is assigned by SQLite; `action` is one of the
/// documented control actions (`tool_propose_denied`, `tool_proposed`, `tool_activated`,
/// `tool_granted`, `tool_rejected`, `tool_revoked`); `detail_json` is the caller's JSON.
pub(all) struct ControlEventRecord {
  seq : Int64
  ts : Int64
  actor : String
  action : String
  tool_id : String?
  session_id : String?
  detail_json : String
}

// --- row mapping ------------------------------------------------------------------------

///|
fn tool_record_from_row(row : @db.ToolRow) -> ToolRecord {
  {
    id: row.id,
    name: row.name,
    version: row.version,
    description: row.description,
    manifest_json: row.manifest_json,
    manifest_sha256: row.manifest_sha256,
    wasm_sha256: row.wasm_sha256,
    entry: row.entry,
    requested_permissions: row.requested_permissions,
    status: row.status,
    scope: row.scope,
    session_id: row.session_id,
    created_by: row.created_by,
    created_at: row.created_at,
    activated_at: row.activated_at,
    revoked_at: row.revoked_at,
  }
}

///|
fn tool_row_from_record(record : ToolRecord) -> @db.ToolRow {
  {
    id: record.id,
    name: record.name,
    version: record.version,
    description: record.description,
    manifest_json: record.manifest_json,
    manifest_sha256: record.manifest_sha256,
    wasm_sha256: record.wasm_sha256,
    entry: record.entry,
    requested_permissions: record.requested_permissions,
    status: record.status,
    scope: record.scope,
    session_id: record.session_id,
    created_by: record.created_by,
    created_at: record.created_at,
    activated_at: record.activated_at,
    revoked_at: record.revoked_at,
  }
}

///|
fn tool_build_record_from_row(row : @db.ToolBuildRow) -> ToolBuildRecord {
  {
    id: row.id,
    tool_id: row.tool_id,
    session_id: row.session_id,
    source_sha256: row.source_sha256,
    wasm_sha256: row.wasm_sha256,
    artifact_dir: row.artifact_dir,
    validation_json: row.validation_json,
    validation_status: row.validation_status,
    created_at: row.created_at,
  }
}

///|
fn tool_build_row_from_record(record : ToolBuildRecord) -> @db.ToolBuildRow {
  {
    id: record.id,
    tool_id: record.tool_id,
    session_id: record.session_id,
    source_sha256: record.source_sha256,
    wasm_sha256: record.wasm_sha256,
    artifact_dir: record.artifact_dir,
    validation_json: record.validation_json,
    validation_status: record.validation_status,
    created_at: record.created_at,
  }
}

///|
fn control_event_record_from_row(
  row : @db.ControlEventRow,
) -> ControlEventRecord {
  {
    seq: row.seq,
    ts: row.ts,
    actor: row.actor,
    action: row.action,
    tool_id: row.tool_id,
    session_id: row.session_id,
    detail_json: row.detail_json,
  }
}

// --- tools and builds -------------------------------------------------------------------

///|
/// One tool by id, or `None`.
pub fn get_tool(home : String, id : String) -> Result[ToolRecord?, String] {
  match @db.get_tool(home, id) {
    Ok(Some(row)) => Ok(Some(tool_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// All tools, newest first (`created_at DESC, id ASC`).
pub fn list_tools(home : String) -> Result[Array[ToolRecord], String] {
  match @db.list_tools(home) {
    Ok(rows) => {
      let records : Array[ToolRecord] = []
      for row in rows {
        records.push(tool_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// Active tools, newest first (`created_at DESC, id ASC`).
pub fn list_active_tools(home : String) -> Result[Array[ToolRecord], String] {
  match @db.list_active_tools(home) {
    Ok(rows) => {
      let records : Array[ToolRecord] = []
      for row in rows {
        records.push(tool_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// The live tool with this name (`pending` or `active`), or `None`.
pub fn find_live_tool_by_name(
  home : String,
  name : String,
) -> Result[ToolRecord?, String] {
  match @db.find_live_tool_by_name(home, name) {
    Ok(Some(row)) => Ok(Some(tool_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// The tool with this `(name, version)` in any status, or `None`.
pub fn find_tool_by_name_version(
  home : String,
  name : String,
  version : String,
) -> Result[ToolRecord?, String] {
  match @db.find_tool_by_name_version(home, name, version) {
    Ok(Some(row)) => Ok(Some(tool_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Count of live tools (`pending` + `active`), for the live-tool quota.
pub fn count_live_tools(home : String) -> Result[Int64, String] {
  match @db.count_live_tools(home) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

///|
/// Count of pending tools, for the pending-proposal quota.
pub fn count_pending_tools(home : String) -> Result[Int64, String] {
  match @db.count_pending_tools(home) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

///|
/// The latest build for a tool (`created_at DESC, rowid DESC`), or `None`.
pub fn get_tool_build(
  home : String,
  tool_id : String,
) -> Result[ToolBuildRecord?, String] {
  match @db.get_tool_build(home, tool_id) {
    Ok(Some(row)) => Ok(Some(tool_build_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Store one proposal atomically: the tool row and its build row in one transaction. The
/// caller validates the artifact first; uniqueness and schema failures roll the whole
/// proposal back. Auto-activation is a separate `activate_tool` call.
pub fn insert_tool_proposal(
  home : String,
  tool : ToolRecord,
  build : ToolBuildRecord,
) -> Result[Unit, String] {
  @db.insert_tool_proposal(
    home,
    tool_row_from_record(tool),
    tool_build_row_from_record(build),
  )
}

// --- grants and tool state ---------------------------------------------------------------

///|
/// Activate a tool and create its capability grant in one transaction. `scope` is
/// `"session"` or `"shared"`, `grant_kind` is `"auto"` or `"person"`, and
/// `capabilities_json` is the granted set (Phase 1: the requested set).
pub fn activate_tool(
  home : String,
  id : String,
  grant_id : String,
  scope : String,
  granted_by : String,
  grant_kind : String,
  capabilities_json : String,
  ts : Int64,
) -> Result[Unit, String] {
  @db.activate_tool(
    home, id, grant_id, scope, granted_by, grant_kind, capabilities_json, ts,
  )
}

///|
/// Reject a pending proposal (`pending` → `rejected`). Any other state is an error.
pub fn reject_tool(
  home : String,
  id : String,
  ts : Int64,
) -> Result[Unit, String] {
  @db.reject_tool(home, id, ts)
}

///|
/// Revoke an active tool (`active` → `revoked`): sets the tool's `revoked_at` and its live
/// grant's `revoked_at` in one transaction. Removing the active artifact is the caller's
/// job.
pub fn revoke_tool(
  home : String,
  id : String,
  ts : Int64,
) -> Result[Unit, String] {
  @db.revoke_tool(home, id, ts)
}

// --- control events ---------------------------------------------------------------------

///|
/// Append one control event (append-only; `seq` is assigned by SQLite). `tool_id` and
/// `session_id` may be `None`; `detail_json` is the caller's JSON object and `ts` Unix
/// seconds.
pub fn append_control_event(
  home : String,
  actor : String,
  action : String,
  tool_id : String?,
  session_id : String?,
  detail_json : String,
  ts : Int64,
) -> Result[Unit, String] {
  @db.append_control_event(
    home, actor, action, tool_id, session_id, detail_json, ts,
  )
}

///|
/// Every control event, oldest first (`seq ASC`).
pub fn list_control_events(
  home : String,
) -> Result[Array[ControlEventRecord], String] {
  match @db.list_control_events(home) {
    Ok(rows) => {
      let records : Array[ControlEventRecord] = []
      for row in rows {
        records.push(control_event_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}
