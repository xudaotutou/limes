///|
/// Person-managed registries on schema v5+ (ADR 0035): LLM providers, MCP servers and their
/// per-session allowlists, Git-imported skills, secret metadata and the managed toolhost
/// singleton.
///
/// The database stores metadata and references only. Secret values live as files under the
/// console-owned secrets directory; `credential_ref` is a `secrets.id` and is enforced by a
/// foreign key with `ON DELETE RESTRICT`, so a referenced secret cannot be deleted. The
/// server validates all input and renders JSON; these functions enforce the schema's
/// primary keys, the single-default-provider index and the foreign keys, and keep
/// `created_at` stable across an update.
///
/// All public entry points are home-based like `tools.mbt`: they open (and if needed
/// create/migrate) `<home>/console.db`, run the read or transaction, and close it.
/// MCP server writes/deletes/allowlists and the toolhost singleton enqueue a
/// `refresh_mcp_catalogs` outbox row in the same transaction as the fact (see `outbox.mbt`).

///|
let provider_columns_sql : String = "name, base_url, style, api_tags_json, anthropic_version, credential_ref, is_default, enabled, created_at, updated_at"

///|
let mcp_server_columns_sql : String = "name, url, auth_header, credential_ref, tools_json, artifact_json, enabled, created_at, updated_at"

///|
let skill_columns_sql : String = "name, description, source, source_url, source_ref, \"commit\", manifest_sha256, enabled, created_at, updated_at"

///|
let secret_columns_sql : String = "id, kind, label, fingerprint, created_at, updated_at"

///|
let toolhost_columns_sql : String = "mode, url, image, status, detail, updated_at"

///|
/// One LLM provider row. `api_tags_json` is a JSON array of strings; `credential_ref` is the
/// id of the secret holding the provider credential (`None` = no credential configured);
/// `is_default` is true for at most one row (`providers_one_default`).
pub(all) struct ProviderRow {
  name : String
  base_url : String
  style : String
  api_tags_json : String
  anthropic_version : String?
  credential_ref : String?
  is_default : Bool
  enabled : Bool
  created_at : Int64
  updated_at : Int64
}

///|
/// One person-configured MCP server row. `tools_json` is the canonical JSON array of
/// `{name, description, inputSchema}`; `artifact_json` is the optional tool-artifact
/// metadata object; `credential_ref` is a `secrets.id` or `None`.
pub(all) struct McpServerRow {
  name : String
  url : String
  auth_header : String
  credential_ref : String?
  tools_json : String
  artifact_json : String?
  enabled : Bool
  created_at : Int64
  updated_at : Int64
}

///|
/// One Git-imported skill row. `source` is `"git"`; `source_ref` is the requested ref or
/// `None`; `commit` is the resolved 40-hex commit; `manifest_sha256` is the digest of the
/// imported skill directory's `SKILL.md`.
pub(all) struct SkillRow {
  name : String
  description : String
  source : String
  source_url : String
  source_ref : String?
  commit : String
  manifest_sha256 : String
  enabled : Bool
  created_at : Int64
  updated_at : Int64
}

///|
/// One secret's metadata: the value itself lives only in `<secrets_dir>/<id>`.
/// `fingerprint` is the SHA-256 hex digest of the value, so the person can tell two
/// secrets apart without the console or DB ever holding the value.
pub(all) struct SecretRow {
  id : String
  kind : String
  label : String
  fingerprint : String
  created_at : Int64
  updated_at : Int64
}

///|
/// The managed-toolhost singleton (row `id = 1`): `mode` is `"managed"` or `"external"`,
/// `status` is the last reported lifecycle state (`running`, `stopped`, `failed`,
/// `unsupported` or `external`), `detail` is the human-readable reason.
pub(all) struct ToolhostRow {
  mode : String
  url : String
  image : String
  status : String
  detail : String
  updated_at : Int64
}

///|
fn provider_from_stmt(stmt : Stmt) -> ProviderRow {
  {
    name: column_text(stmt, 0),
    base_url: column_text(stmt, 1),
    style: column_text(stmt, 2),
    api_tags_json: column_text(stmt, 3),
    anthropic_version: column_text_opt(stmt, 4),
    credential_ref: column_text_opt(stmt, 5),
    is_default: column_int64(stmt, 6) != 0,
    enabled: column_int64(stmt, 7) != 0,
    created_at: column_int64(stmt, 8),
    updated_at: column_int64(stmt, 9),
  }
}

///|
fn mcp_server_from_stmt(stmt : Stmt) -> McpServerRow {
  {
    name: column_text(stmt, 0),
    url: column_text(stmt, 1),
    auth_header: column_text(stmt, 2),
    credential_ref: column_text_opt(stmt, 3),
    tools_json: column_text(stmt, 4),
    artifact_json: column_text_opt(stmt, 5),
    enabled: column_int64(stmt, 6) != 0,
    created_at: column_int64(stmt, 7),
    updated_at: column_int64(stmt, 8),
  }
}

///|
fn skill_from_stmt(stmt : Stmt) -> SkillRow {
  {
    name: column_text(stmt, 0),
    description: column_text(stmt, 1),
    source: column_text(stmt, 2),
    source_url: column_text(stmt, 3),
    source_ref: column_text_opt(stmt, 4),
    commit: column_text(stmt, 5),
    manifest_sha256: column_text(stmt, 6),
    enabled: column_int64(stmt, 7) != 0,
    created_at: column_int64(stmt, 8),
    updated_at: column_int64(stmt, 9),
  }
}

///|
fn secret_from_stmt(stmt : Stmt) -> SecretRow {
  {
    id: column_text(stmt, 0),
    kind: column_text(stmt, 1),
    label: column_text(stmt, 2),
    fingerprint: column_text(stmt, 3),
    created_at: column_int64(stmt, 4),
    updated_at: column_int64(stmt, 5),
  }
}

///|
fn toolhost_from_stmt(stmt : Stmt) -> ToolhostRow {
  {
    mode: column_text(stmt, 0),
    url: column_text(stmt, 1),
    image: column_text(stmt, 2),
    status: column_text(stmt, 3),
    detail: column_text(stmt, 4),
    updated_at: column_int64(stmt, 5),
  }
}

// --- providers --------------------------------------------------------------------------

///|
fn query_provider_rows(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[ProviderRow], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[ProviderRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(provider_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
fn get_provider_conn(
  conn : @sqlite3.Connection,
  name : String,
) -> Result[ProviderRow?, String] {
  let rows = match
    query_provider_rows(
      conn,
      "SELECT " +
      provider_columns_sql +
      " FROM providers WHERE name = ? LIMIT 1",
      [Bind::Text(name)],
    ) {
    Ok(values) => values
    Err(error) => return Err(error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
fn get_mcp_server_conn(
  conn : @sqlite3.Connection,
  name : String,
) -> Result[McpServerRow?, String] {
  let rows = match
    query_mcp_server_rows(
      conn,
      "SELECT " +
      mcp_server_columns_sql +
      " FROM mcp_servers WHERE name = ? LIMIT 1",
      [Bind::Text(name)],
    ) {
    Ok(values) => values
    Err(error) => return Err(error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
fn get_skill_conn(
  conn : @sqlite3.Connection,
  name : String,
) -> Result[SkillRow?, String] {
  let rows = match
    query_skill_rows(
      conn,
      "SELECT " + skill_columns_sql + " FROM skills WHERE name = ? LIMIT 1",
      [Bind::Text(name)],
    ) {
    Ok(values) => values
    Err(error) => return Err(error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
/// All providers in creation order (`created_at ASC, name ASC`).
pub fn list_providers(home : String) -> Result[Array[ProviderRow], String] {
  let prefix = "could not read providers: "
  with_control_db(home, prefix, conn => {
    match
      query_provider_rows(
        conn,
        "SELECT " +
        provider_columns_sql +
        " FROM providers ORDER BY created_at ASC, name ASC",
        [],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// One provider by name, or `None`.
pub fn get_provider(
  home : String,
  name : String,
) -> Result[ProviderRow?, String] {
  let prefix = "could not read provider: "
  with_control_db(home, prefix, conn => {
    match get_provider_conn(conn, name) {
      Ok(value) => Ok(value)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Insert or update one provider and return the stored row. A new row takes `row.created_at`
/// and `row.updated_at`; an existing row keeps its original `created_at`. When `is_default`
/// is true every other row's default flag is cleared first (the partial unique index
/// `providers_one_default` allows at most one), so `row.is_default = true` always wins.
/// A `credential_ref` that names no secret row is refused by the foreign key.
pub fn upsert_provider(
  home : String,
  row : ProviderRow,
) -> Result[ProviderRow, String] {
  let prefix = "could not save provider: "
  if row.name.trim().length() == 0 {
    return Err(prefix + "provider name must not be empty")
  }
  with_control_db(home, prefix, conn => {
    let existing = match get_provider_conn(conn, row.name) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    let created_at = match existing {
      Some(old) => old.created_at
      None => row.created_at
    }
    let stored : ProviderRow = { ..row, created_at, }
    match
      in_transaction(conn, prefix, () => {
        if row.is_default {
          match
            run_write(
              conn,
              "UPDATE providers SET is_default = 0, updated_at = ? WHERE is_default = 1 AND name != ?",
              [Bind::Int(row.updated_at), Bind::Text(row.name)],
            ) {
            Err(error) => return Err(prefix + error)
            Ok(_) => ()
          }
        }
        match existing {
          None =>
            match
              run_write(
                conn,
                "INSERT INTO providers(name, base_url, style, api_tags_json, anthropic_version, credential_ref, is_default, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                  Bind::Text(stored.name),
                  Bind::Text(stored.base_url),
                  Bind::Text(stored.style),
                  Bind::Text(stored.api_tags_json),
                  bind_opt(stored.anthropic_version),
                  bind_opt(stored.credential_ref),
                  Bind::Int(if stored.is_default { 1L } else { 0L }),
                  Bind::Int(if stored.enabled { 1L } else { 0L }),
                  Bind::Int(stored.created_at),
                  Bind::Int(stored.updated_at),
                ],
              ) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
          Some(_) =>
            match
              run_write(
                conn,
                "UPDATE providers SET base_url = ?, style = ?, api_tags_json = ?, anthropic_version = ?, credential_ref = ?, is_default = ?, enabled = ?, updated_at = ? WHERE name = ?",
                [
                  Bind::Text(stored.base_url),
                  Bind::Text(stored.style),
                  Bind::Text(stored.api_tags_json),
                  bind_opt(stored.anthropic_version),
                  bind_opt(stored.credential_ref),
                  Bind::Int(if stored.is_default { 1L } else { 0L }),
                  Bind::Int(if stored.enabled { 1L } else { 0L }),
                  Bind::Int(stored.updated_at),
                  Bind::Text(stored.name),
                ],
              ) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
        }
        Ok(())
      }) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
    match get_provider_conn(conn, row.name) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "provider \"" + row.name + "\" disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Delete a provider. `provider_sessions` rows naming it are removed by the cascade. When
/// the deleted row was the default, the first remaining enabled provider (by
/// `created_at ASC, name ASC`) becomes the default, or there is no default when none is
/// enabled. Returns `false` when the provider was already missing.
pub fn delete_provider(
  home : String,
  name : String,
  ts : Int64,
) -> Result[Bool, String] {
  let prefix = "could not delete provider: "
  with_control_db(home, prefix, conn => {
    let existing = match get_provider_conn(conn, name) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    match existing {
      None => Ok(false)
      Some(current) =>
        match
          in_transaction(conn, prefix, () => {
            match
              run_write(conn, "DELETE FROM providers WHERE name = ?", [
                Bind::Text(name),
              ]) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
            if current.is_default {
              match
                run_write(
                  conn,
                  "UPDATE providers SET is_default = 1, updated_at = ? WHERE name = (SELECT name FROM providers WHERE enabled = 1 ORDER BY created_at ASC, name ASC LIMIT 1)",
                  [Bind::Int(ts)],
                ) {
                Err(error) => return Err(prefix + error)
                Ok(_) => ()
              }
            }
            Ok(())
          }) {
          Err(error) => Err(error)
          Ok(_) => Ok(true)
        }
    }
  })
}

///|
/// Make `name` the default provider: it must exist and be enabled. Other defaults are
/// cleared in the same transaction; `updated_at` of both the new and former default rows is
/// refreshed to `ts`. Returns the new default row.
pub fn set_default_provider(
  home : String,
  name : String,
  ts : Int64,
) -> Result[ProviderRow, String] {
  let prefix = "could not set default provider: "
  with_control_db(home, prefix, conn => {
    let existing = match get_provider_conn(conn, name) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    let current = match existing {
      Some(value) => value
      None => return Err(prefix + "provider \"" + name + "\" does not exist")
    }
    if !current.enabled {
      return Err(prefix + "provider \"" + name + "\" is disabled")
    }
    match
      in_transaction(conn, prefix, () => {
        match
          run_write(
            conn,
            "UPDATE providers SET is_default = 0, updated_at = ? WHERE is_default = 1 AND name != ?",
            [Bind::Int(ts), Bind::Text(name)],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
        match
          run_write(
            conn,
            "UPDATE providers SET is_default = 1, updated_at = ? WHERE name = ?",
            [Bind::Int(ts), Bind::Text(name)],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
        Ok(())
      }) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
    match get_provider_conn(conn, name) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "provider \"" + name + "\" disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Reconcile the default flag with the enabled rows: if the current default is enabled it
/// stays; otherwise the first enabled provider (`created_at ASC, name ASC`) becomes the
/// default, or every default is cleared when no provider is enabled. Returns the default
/// provider's name or `None`. Used after an update that disables or removes the default.
pub fn ensure_default_provider(
  home : String,
  ts : Int64,
) -> Result[String?, String] {
  let prefix = "could not reconcile the default provider: "
  with_control_db(home, prefix, conn => {
    let rows = match
      query_provider_rows(
        conn,
        "SELECT " +
        provider_columns_sql +
        " FROM providers ORDER BY created_at ASC, name ASC",
        [],
      ) {
      Ok(values) => values
      Err(error) => return Err(prefix + error)
    }
    let mut current : String? = None
    let mut first_enabled : String? = None
    for row in rows {
      if row.is_default && row.enabled {
        current = Some(row.name)
      }
      if row.enabled && first_enabled is None {
        first_enabled = Some(row.name)
      }
    }
    match current {
      Some(name) => Ok(Some(name))
      None =>
        match first_enabled {
          Some(name) =>
            match
              in_transaction(conn, prefix, () => {
                match
                  run_write(
                    conn,
                    "UPDATE providers SET is_default = 0, updated_at = ? WHERE is_default = 1",
                    [Bind::Int(ts)],
                  ) {
                  Err(error) => return Err(prefix + error)
                  Ok(_) => ()
                }
                match
                  run_write(
                    conn,
                    "UPDATE providers SET is_default = 1, updated_at = ? WHERE name = ?",
                    [Bind::Int(ts), Bind::Text(name)],
                  ) {
                  Err(error) => return Err(prefix + error)
                  Ok(_) => ()
                }
                Ok(())
              }) {
              Err(error) => Err(error)
              Ok(_) => Ok(Some(name))
            }
          None =>
            match
              run_write(
                conn,
                "UPDATE providers SET is_default = 0, updated_at = ? WHERE is_default = 1",
                [Bind::Int(ts)],
              ) {
              Err(error) => Err(prefix + error)
              Ok(_) => Ok(None)
            }
        }
    }
  })
}

///|
/// The provider override for a session, or `None` when the session follows the default.
pub fn get_session_provider(
  home : String,
  session : String,
) -> Result[String?, String] {
  let prefix = "could not read the session provider: "
  with_control_db(home, prefix, conn => {
    match
      query_text_column(
        conn,
        "SELECT provider FROM provider_sessions WHERE session = ? LIMIT 1",
        [Bind::Text(session)],
      ) {
      Ok(values) =>
        if values.length() == 0 {
          Ok(None)
        } else {
          Ok(Some(values[0]))
        }
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Every per-session provider override as `(session, provider)` pairs, ordered by session.
pub fn list_provider_sessions(
  home : String,
) -> Result[Array[(String, String)], String] {
  let prefix = "could not read the session providers: "
  with_control_db(home, prefix, conn => {
    let stmt = match
      prepare_stmt(
        conn, "SELECT session, provider FROM provider_sessions ORDER BY session ASC",
      ) {
      Ok(value) => value
      Err(error) => return Err(prefix + error)
    }
    defer finalize_stmt(stmt)
    let pairs : Array[(String, String)] = []
    while true {
      match step_stmt(stmt) {
        Ok(true) => pairs.push((column_text(stmt, 0), column_text(stmt, 1)))
        Ok(false) => break
        Err(error) => return Err(prefix + error)
      }
    }
    Ok(pairs)
  })
}

///|
/// Remove every session override that names `provider`. Called when the provider is
/// disabled so the session follows the default instead of a stale override row.
pub fn clear_provider_sessions_for(
  home : String,
  provider : String,
) -> Result[Unit, String] {
  let prefix = "could not clear the session providers: "
  with_control_db(home, prefix, conn => {
    match
      run_write(conn, "DELETE FROM provider_sessions WHERE provider = ?", [
        Bind::Text(provider),
      ]) {
      Ok(_) => Ok(())
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Set or clear a session's provider override. `Some(name)` must name an existing provider
/// (the foreign key refuses an unknown name); `None` removes the override so the session
/// follows the default again.
pub fn set_session_provider(
  home : String,
  session : String,
  provider : String?,
) -> Result[Unit, String] {
  let prefix = "could not set the session provider: "
  with_control_db(home, prefix, conn => {
    match provider {
      None =>
        match
          run_write(conn, "DELETE FROM provider_sessions WHERE session = ?", [
            Bind::Text(session),
          ]) {
          Err(error) => Err(prefix + error)
          Ok(_) => Ok(())
        }
      Some(name) => {
        let existing = match get_provider_conn(conn, name) {
          Err(error) => return Err(prefix + error)
          Ok(value) => value
        }
        match existing {
          None =>
            return Err(prefix + "provider \"" + name + "\" does not exist")
          Some(_) => ()
        }
        match
          run_write(
            conn,
            "INSERT OR REPLACE INTO provider_sessions(session, provider) VALUES (?, ?)",
            [Bind::Text(session), Bind::Text(name)],
          ) {
          Err(error) => Err(prefix + error)
          Ok(_) => Ok(())
        }
      }
    }
  })
}

// --- MCP servers ------------------------------------------------------------------------

///|
fn query_mcp_server_rows(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[McpServerRow], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[McpServerRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(mcp_server_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
/// All MCP servers in creation order (`created_at ASC, name ASC`).
pub fn list_mcp_servers(home : String) -> Result[Array[McpServerRow], String] {
  let prefix = "could not read MCP servers: "
  with_control_db(home, prefix, conn => {
    match
      query_mcp_server_rows(
        conn,
        "SELECT " +
        mcp_server_columns_sql +
        " FROM mcp_servers ORDER BY created_at ASC, name ASC",
        [],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// One MCP server by name, or `None`.
pub fn get_mcp_server(
  home : String,
  name : String,
) -> Result[McpServerRow?, String] {
  let prefix = "could not read MCP server: "
  with_control_db(home, prefix, conn => {
    match get_mcp_server_conn(conn, name) {
      Ok(value) => Ok(value)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Insert or update one MCP server and return the stored row. Existing rows keep their
/// `created_at`. `credential_ref` must name an existing secret row or be `None` (foreign
/// key); the allowlist rows are managed separately with `set_mcp_server_allowlist`.
///
/// The write and its `refresh_mcp_catalogs` outbox row share one transaction, so a failed
/// outbox insert rolls the server write back (and a failed write enqueues nothing).
pub fn upsert_mcp_server(
  home : String,
  row : McpServerRow,
) -> Result[McpServerRow, String] {
  let prefix = "could not save MCP server: "
  if row.name.trim().length() == 0 {
    return Err(prefix + "MCP server name must not be empty")
  }
  with_control_db(home, prefix, conn => {
    match
      in_transaction(conn, prefix, () => {
        let existing = match get_mcp_server_conn(conn, row.name) {
          Err(error) => return Err(prefix + error)
          Ok(value) => value
        }
        let created_at = match existing {
          Some(old) => old.created_at
          None => row.created_at
        }
        let stored : McpServerRow = { ..row, created_at, }
        match existing {
          None =>
            match
              run_write(
                conn,
                "INSERT INTO mcp_servers(name, url, auth_header, credential_ref, tools_json, artifact_json, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                  Bind::Text(stored.name),
                  Bind::Text(stored.url),
                  Bind::Text(stored.auth_header),
                  bind_opt(stored.credential_ref),
                  Bind::Text(stored.tools_json),
                  bind_opt(stored.artifact_json),
                  Bind::Int(if stored.enabled { 1L } else { 0L }),
                  Bind::Int(stored.created_at),
                  Bind::Int(stored.updated_at),
                ],
              ) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
          Some(_) =>
            match
              run_write(
                conn,
                "UPDATE mcp_servers SET url = ?, auth_header = ?, credential_ref = ?, tools_json = ?, artifact_json = ?, enabled = ?, updated_at = ? WHERE name = ?",
                [
                  Bind::Text(stored.url),
                  Bind::Text(stored.auth_header),
                  bind_opt(stored.credential_ref),
                  Bind::Text(stored.tools_json),
                  bind_opt(stored.artifact_json),
                  Bind::Int(if stored.enabled { 1L } else { 0L }),
                  Bind::Int(stored.updated_at),
                  Bind::Text(stored.name),
                ],
              ) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
        }
        match
          enqueue_outbox_conn(
            conn,
            stored.updated_at,
            outbox_fact_kind_mcp_server,
            stored.name,
            outbox_action_refresh_mcp_catalogs,
            outbox_target_mcp_catalogs,
            "upsert_mcp_server",
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
        Ok(())
      }) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
    match get_mcp_server_conn(conn, row.name) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "MCP server \"" + row.name + "\" disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Delete an MCP server. Its `mcp_server_sessions` allowlist rows are removed by the
/// cascade. Returns `false` when it was already missing (and enqueues nothing). A real
/// delete and its `refresh_mcp_catalogs` outbox row share one transaction.
pub fn delete_mcp_server(home : String, name : String) -> Result[Bool, String] {
  let prefix = "could not delete MCP server: "
  with_control_db(home, prefix, conn => {
    // The existence check and the delete+enqueue run in the same transaction, so a
    // concurrent delete cannot enqueue a row for a fact this call did not remove.
    let mut deleted = false
    match
      in_transaction(conn, prefix, () => {
        let existing = match get_mcp_server_conn(conn, name) {
          Err(error) => return Err(prefix + error)
          Ok(value) => value
        }
        match existing {
          None => Ok(())
          Some(_) => {
            match
              run_write(conn, "DELETE FROM mcp_servers WHERE name = ?", [
                Bind::Text(name),
              ]) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
            match
              enqueue_outbox_conn(
                conn,
                outbox_now_seconds(),
                outbox_fact_kind_mcp_server,
                name,
                outbox_action_refresh_mcp_catalogs,
                outbox_target_mcp_catalogs,
                "delete_mcp_server",
              ) {
              Err(error) => return Err(prefix + error)
              Ok(_) => ()
            }
            deleted = true
            Ok(())
          }
        }
      }) {
      Err(error) => Err(error)
      Ok(_) => Ok(deleted)
    }
  })
}

///|
/// One server's session allowlist, sorted; an empty array means no allowlist rows exist,
/// which the server renders as `sessions: null` (every session is allowed).
pub fn list_mcp_server_allowlist(
  home : String,
  server : String,
) -> Result[Array[String], String] {
  let prefix = "could not read the MCP server allowlist: "
  with_control_db(home, prefix, conn => {
    match
      query_text_column(
        conn,
        "SELECT session FROM mcp_server_sessions WHERE server = ? ORDER BY session ASC",
        [Bind::Text(server)],
      ) {
      Ok(values) => Ok(values)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Every allowlist row as `(server, session)` pairs, ordered by server then session. The
/// server builds the allowlists for all MCP servers from one query.
pub fn list_mcp_server_sessions(
  home : String,
) -> Result[Array[(String, String)], String] {
  let prefix = "could not read the MCP server allowlists: "
  with_control_db(home, prefix, conn => {
    let stmt = match
      prepare_stmt(
        conn, "SELECT server, session FROM mcp_server_sessions ORDER BY server ASC, session ASC",
      ) {
      Ok(value) => value
      Err(error) => return Err(prefix + error)
    }
    defer finalize_stmt(stmt)
    let pairs : Array[(String, String)] = []
    while true {
      match step_stmt(stmt) {
        Ok(true) => pairs.push((column_text(stmt, 0), column_text(stmt, 1)))
        Ok(false) => break
        Err(error) => return Err(prefix + error)
      }
    }
    Ok(pairs)
  })
}

///|
/// Replace one server's allowlist in one transaction. `None` or an empty array clears every
/// row (all sessions become allowed again); otherwise the server's old rows are deleted and
/// the unique, non-empty session ids are inserted (duplicates collapse to one row, sorted
/// for a stable order). The server must exist (foreign key). The same transaction enqueues
/// one `refresh_mcp_catalogs` outbox row (`fact_kind="mcp_server"`, `fact_id=server`).
pub fn set_mcp_server_allowlist(
  home : String,
  server : String,
  sessions : Array[String]?,
) -> Result[Unit, String] {
  let prefix = "could not save the MCP server allowlist: "
  with_control_db(home, prefix, conn => {
    let unique : Array[String] = []
    match sessions {
      None => ()
      Some(values) =>
        for value in values {
          let session = value.trim().to_owned()
          if session.length() == 0 {
            return Err(prefix + "session ids must not be empty")
          }
          let mut seen = false
          for prior in unique {
            if prior == session {
              seen = true
            }
          }
          if !seen {
            unique.push(session)
          }
        }
    }
    unique.sort_by(fn(left, right) { left.compare(right) })
    in_transaction(conn, prefix, () => {
      // Check existence inside the transaction so the allowlist replace + outbox enqueue
      // commit or roll back as one unit.
      let existing = match get_mcp_server_conn(conn, server) {
        Err(error) => return Err(prefix + error)
        Ok(value) => value
      }
      match existing {
        None =>
          return Err(prefix + "MCP server \"" + server + "\" does not exist")
        Some(_) => ()
      }
      match
        run_write(conn, "DELETE FROM mcp_server_sessions WHERE server = ?", [
          Bind::Text(server),
        ]) {
        Err(error) => return Err(prefix + error)
        Ok(_) => ()
      }
      for session in unique {
        match
          run_write(
            conn,
            "INSERT INTO mcp_server_sessions(server, session) VALUES (?, ?)",
            [Bind::Text(server), Bind::Text(session)],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
      }
      match
        enqueue_outbox_conn(
          conn,
          outbox_now_seconds(),
          outbox_fact_kind_mcp_server,
          server,
          outbox_action_refresh_mcp_catalogs,
          outbox_target_mcp_catalogs,
          "set_mcp_server_allowlist",
        ) {
        Err(error) => return Err(prefix + error)
        Ok(_) => ()
      }
      Ok(())
    })
  })
}

// --- skills -----------------------------------------------------------------------------

///|
fn query_skill_rows(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[SkillRow], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[SkillRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(skill_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
/// All imported skills, ordered by name.
pub fn list_skills(home : String) -> Result[Array[SkillRow], String] {
  let prefix = "could not read skills: "
  with_control_db(home, prefix, conn => {
    match
      query_skill_rows(
        conn,
        "SELECT " + skill_columns_sql + " FROM skills ORDER BY name ASC",
        [],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// One skill by name, or `None`.
pub fn get_skill(home : String, name : String) -> Result[SkillRow?, String] {
  let prefix = "could not read skill: "
  with_control_db(home, prefix, conn => {
    match get_skill_conn(conn, name) {
      Ok(value) => Ok(value)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Insert or update one skill and return the stored row. A re-import of the same name
/// keeps the original `created_at` and replaces the mutable metadata (`description`,
/// `source`, `source_url`, `source_ref`, `commit`, `manifest_sha256`, `enabled`,
/// `updated_at`), matching "a re-import replaces the same name".
pub fn upsert_skill(home : String, row : SkillRow) -> Result[SkillRow, String] {
  let prefix = "could not save skill: "
  if row.name.trim().length() == 0 {
    return Err(prefix + "skill name must not be empty")
  }
  if row.source != "git" {
    return Err(
      prefix + "skill source must be \"git\", got \"" + row.source + "\"",
    )
  }
  with_control_db(home, prefix, conn => {
    let existing = match get_skill_conn(conn, row.name) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    let created_at = match existing {
      Some(old) => old.created_at
      None => row.created_at
    }
    let stored : SkillRow = { ..row, created_at, }
    match existing {
      None =>
        match
          run_write(
            conn,
            "INSERT INTO skills(name, description, source, source_url, source_ref, \"commit\", manifest_sha256, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            [
              Bind::Text(stored.name),
              Bind::Text(stored.description),
              Bind::Text(stored.source),
              Bind::Text(stored.source_url),
              bind_opt(stored.source_ref),
              Bind::Text(stored.commit),
              Bind::Text(stored.manifest_sha256),
              Bind::Int(if stored.enabled { 1L } else { 0L }),
              Bind::Int(stored.created_at),
              Bind::Int(stored.updated_at),
            ],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
      Some(_) =>
        match
          run_write(
            conn,
            "UPDATE skills SET description = ?, source = ?, source_url = ?, source_ref = ?, \"commit\" = ?, manifest_sha256 = ?, enabled = ?, updated_at = ? WHERE name = ?",
            [
              Bind::Text(stored.description),
              Bind::Text(stored.source),
              Bind::Text(stored.source_url),
              bind_opt(stored.source_ref),
              Bind::Text(stored.commit),
              Bind::Text(stored.manifest_sha256),
              Bind::Int(if stored.enabled { 1L } else { 0L }),
              Bind::Int(stored.updated_at),
              Bind::Text(stored.name),
            ],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
    }
    match get_skill_conn(conn, row.name) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "skill \"" + row.name + "\" disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Delete a skill row by name. Returns `false` when it was already missing; removing the
/// skill directory and the audit row are the caller's job.
pub fn delete_skill(home : String, name : String) -> Result[Bool, String] {
  let prefix = "could not delete skill: "
  with_control_db(home, prefix, conn => {
    let existing = match get_skill_conn(conn, name) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    match existing {
      None => Ok(false)
      Some(_) =>
        match
          run_write(conn, "DELETE FROM skills WHERE name = ?", [
            Bind::Text(name),
          ]) {
          Err(error) => Err(prefix + error)
          Ok(_) => Ok(true)
        }
    }
  })
}

// --- secrets (metadata only) ------------------------------------------------------------

///|
fn query_secret_rows(
  conn : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Result[Array[SecretRow], String] {
  let stmt = match prepare_stmt(conn, sql) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, binds) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let rows : Array[SecretRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => rows.push(secret_from_stmt(stmt))
      Ok(false) => break
      Err(error) => return Err(error)
    }
  }
  Ok(rows)
}

///|
fn get_secret_conn(
  conn : @sqlite3.Connection,
  id : String,
) -> Result[SecretRow?, String] {
  let rows = match
    query_secret_rows(
      conn,
      "SELECT " + secret_columns_sql + " FROM secrets WHERE id = ? LIMIT 1",
      [Bind::Text(id)],
    ) {
    Ok(values) => values
    Err(error) => return Err(error)
  }
  if rows.length() == 0 {
    Ok(None)
  } else {
    Ok(Some(rows[0]))
  }
}

///|
/// All secret metadata in creation order (`created_at ASC, id ASC`); never a value.
pub fn list_secrets(home : String) -> Result[Array[SecretRow], String] {
  let prefix = "could not read secrets: "
  with_control_db(home, prefix, conn => {
    match
      query_secret_rows(
        conn,
        "SELECT " +
        secret_columns_sql +
        " FROM secrets ORDER BY created_at ASC, id ASC",
        [],
      ) {
      Ok(rows) => Ok(rows)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// One secret's metadata by id, or `None`.
pub fn get_secret(home : String, id : String) -> Result[SecretRow?, String] {
  let prefix = "could not read secret: "
  with_control_db(home, prefix, conn => {
    match get_secret_conn(conn, id) {
      Ok(value) => Ok(value)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Insert or update one secret's metadata and return the stored row. Existing rows keep
/// their `created_at`. The value is never passed here; `fingerprint` is its digest.
pub fn upsert_secret(
  home : String,
  row : SecretRow,
) -> Result[SecretRow, String] {
  let prefix = "could not save secret: "
  if row.id.trim().length() == 0 {
    return Err(prefix + "secret id must not be empty")
  }
  with_control_db(home, prefix, conn => {
    let existing = match get_secret_conn(conn, row.id) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    let created_at = match existing {
      Some(old) => old.created_at
      None => row.created_at
    }
    let stored : SecretRow = { ..row, created_at, }
    match existing {
      None =>
        match
          run_write(
            conn,
            "INSERT INTO secrets(id, kind, label, fingerprint, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)",
            [
              Bind::Text(stored.id),
              Bind::Text(stored.kind),
              Bind::Text(stored.label),
              Bind::Text(stored.fingerprint),
              Bind::Int(stored.created_at),
              Bind::Int(stored.updated_at),
            ],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
      Some(_) =>
        match
          run_write(
            conn,
            "UPDATE secrets SET kind = ?, label = ?, fingerprint = ?, updated_at = ? WHERE id = ?",
            [
              Bind::Text(stored.kind),
              Bind::Text(stored.label),
              Bind::Text(stored.fingerprint),
              Bind::Int(stored.updated_at),
              Bind::Text(stored.id),
            ],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
    }
    match get_secret_conn(conn, row.id) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "secret \"" + row.id + "\" disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Every provider and MCP server that references a secret, as `"provider:<name>"` or
/// `"mcp_server:<name>"`, ordered for a stable message. Empty means the secret is
/// unreferenced and deletable.
pub fn secret_references(
  home : String,
  id : String,
) -> Result[Array[String], String] {
  let prefix = "could not read secret references: "
  with_control_db(home, prefix, conn => {
    let refs : Array[String] = []
    let providers = match
      query_text_column(
        conn,
        "SELECT name FROM providers WHERE credential_ref = ? ORDER BY name ASC",
        [Bind::Text(id)],
      ) {
      Ok(values) => values
      Err(error) => return Err(prefix + error)
    }
    for name in providers {
      refs.push("provider:" + name)
    }
    let servers = match
      query_text_column(
        conn,
        "SELECT name FROM mcp_servers WHERE credential_ref = ? ORDER BY name ASC",
        [Bind::Text(id)],
      ) {
      Ok(values) => values
      Err(error) => return Err(prefix + error)
    }
    for name in servers {
      refs.push("mcp_server:" + name)
    }
    Ok(refs)
  })
}

///|
/// Delete a secret's metadata. A secret still referenced by a provider or MCP server is
/// refused (the foreign key `ON DELETE RESTRICT` enforces it, and the error names the
/// referencing rows so the caller can return a 409). Returns `false` when the id was
/// already missing. Removing the secret file is the caller's job; delete the row first so
/// a failed file removal cannot leave a referenced secret value orphaned.
pub fn delete_secret(home : String, id : String) -> Result[Bool, String] {
  let prefix = "could not delete secret: "
  with_control_db(home, prefix, conn => {
    let existing = match get_secret_conn(conn, id) {
      Err(error) => return Err(prefix + error)
      Ok(value) => value
    }
    match existing {
      None => Ok(false)
      Some(_) => {
        let refs = match
          query_text_column(
            conn,
            "SELECT 'provider:' || name FROM providers WHERE credential_ref = ? UNION ALL SELECT 'mcp_server:' || name FROM mcp_servers WHERE credential_ref = ? ORDER BY 1",
            [Bind::Text(id), Bind::Text(id)],
          ) {
          Ok(values) => values
          Err(error) => return Err(prefix + error)
        }
        if refs.length() > 0 {
          return Err(
            prefix +
            "secret \"" +
            id +
            "\" is still referenced by " +
            refs.join(", "),
          )
        }
        match
          run_write(conn, "DELETE FROM secrets WHERE id = ?", [Bind::Text(id)]) {
          Err(error) => Err(prefix + error)
          Ok(_) => Ok(true)
        }
      }
    }
  })
}

// --- toolhost singleton -----------------------------------------------------------------

///|
fn query_toolhost_conn(
  conn : @sqlite3.Connection,
) -> Result[ToolhostRow?, String] {
  let stmt = match
    prepare_stmt(
      conn,
      "SELECT " + toolhost_columns_sql + " FROM toolhost WHERE id = 1 LIMIT 1",
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer finalize_stmt(stmt)
  match step_stmt(stmt) {
    Ok(true) => Ok(Some(toolhost_from_stmt(stmt)))
    Ok(false) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// The stored toolhost state, or `None` before the server has ever recorded one.
pub fn get_toolhost(home : String) -> Result[ToolhostRow?, String] {
  let prefix = "could not read the toolhost state: "
  with_control_db(home, prefix, conn => {
    match query_toolhost_conn(conn) {
      Ok(value) => Ok(value)
      Err(error) => Err(prefix + error)
    }
  })
}

///|
/// Insert or replace the singleton toolhost row (`id = 1`) and return the stored row.
/// `mode` must be `"managed"` or `"external"` (schema CHECK). The write and its
/// `refresh_mcp_catalogs` outbox row (`fact_kind="toolhost"`, `fact_id="singleton"`) share
/// one transaction.
pub fn save_toolhost(
  home : String,
  row : ToolhostRow,
) -> Result[ToolhostRow, String] {
  let prefix = "could not save the toolhost state: "
  if row.mode != "managed" && row.mode != "external" {
    return Err(
      prefix +
      "mode must be \"managed\" or \"external\", got \"" +
      row.mode +
      "\"",
    )
  }
  with_control_db(home, prefix, conn => {
    match
      in_transaction(conn, prefix, () => {
        match
          run_write(
            conn,
            "INSERT OR REPLACE INTO toolhost(id, mode, url, image, status, detail, updated_at) VALUES (1, ?, ?, ?, ?, ?, ?)",
            [
              Bind::Text(row.mode),
              Bind::Text(row.url),
              Bind::Text(row.image),
              Bind::Text(row.status),
              Bind::Text(row.detail),
              Bind::Int(row.updated_at),
            ],
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
        match
          enqueue_outbox_conn(
            conn,
            row.updated_at,
            outbox_fact_kind_toolhost,
            "singleton",
            outbox_action_refresh_mcp_catalogs,
            outbox_target_mcp_catalogs,
            "save_toolhost",
          ) {
          Err(error) => return Err(prefix + error)
          Ok(_) => ()
        }
        Ok(())
      }) {
      Err(error) => return Err(error)
      Ok(_) => ()
    }
    match query_toolhost_conn(conn) {
      Ok(Some(saved)) => Ok(saved)
      Ok(None) => Err(prefix + "the toolhost row disappeared")
      Err(error) => Err(prefix + error)
    }
  })
}
