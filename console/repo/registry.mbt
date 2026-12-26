///|
/// Person-managed registry persistence (ADR 0035): providers (and per-session overrides),
/// MCP servers (and allowlists), secret metadata and the managed-toolhost singleton.
///
/// `console/server/registries.mbt` calls these functions instead of `console/db` directly;
/// this module maps the SQL adapter's rows to repository records and back. It does no
/// validation, audit recording, secret-value I/O, filesystem work or spawn — those stay in
/// the server handlers and `console/launcher` — and it never sees a secret value.
/// `SkillRecord` and skill CRUD live in `skills.mbt`.

// --- records ----------------------------------------------------------------------------

///|
/// One provider row in the repository's own vocabulary, including the timestamps the
/// registry API renders. `api_tags_json` stays raw so core keeps parsing/validation;
/// `credential_ref` is a secret id or `None`.
pub(all) struct ProviderEntry {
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
/// One person-configured MCP server row in the repository's own vocabulary. `tools_json`
/// and `artifact_json` stay raw so core keeps parsing/validation; `credential_ref` is a
/// secret id or `None`.
pub(all) struct McpServerEntry {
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
/// One secret's metadata: the value itself lives only in `<secrets_dir>/<id>`.
/// `fingerprint` is the SHA-256 hex digest of the value, so two secrets can be told apart
/// without the console or DB ever holding the value.
pub(all) struct SecretRecord {
  id : String
  kind : String
  label : String
  fingerprint : String
  created_at : Int64
  updated_at : Int64
}

///|
/// The managed-toolhost singleton: `mode` is `"managed"` or `"external"`, `status` is the
/// last reported lifecycle state, `detail` is the human-readable reason.
pub(all) struct ToolhostRecord {
  mode : String
  url : String
  image : String
  status : String
  detail : String
  updated_at : Int64
}

// --- row mapping ------------------------------------------------------------------------

///|
fn provider_entry_from_row(row : @db.ProviderRow) -> ProviderEntry {
  {
    name: row.name,
    base_url: row.base_url,
    style: row.style,
    api_tags_json: row.api_tags_json,
    anthropic_version: row.anthropic_version,
    credential_ref: row.credential_ref,
    is_default: row.is_default,
    enabled: row.enabled,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
fn provider_row_from_entry(entry : ProviderEntry) -> @db.ProviderRow {
  {
    name: entry.name,
    base_url: entry.base_url,
    style: entry.style,
    api_tags_json: entry.api_tags_json,
    anthropic_version: entry.anthropic_version,
    credential_ref: entry.credential_ref,
    is_default: entry.is_default,
    enabled: entry.enabled,
    created_at: entry.created_at,
    updated_at: entry.updated_at,
  }
}

///|
fn mcp_server_entry_from_row(row : @db.McpServerRow) -> McpServerEntry {
  {
    name: row.name,
    url: row.url,
    auth_header: row.auth_header,
    credential_ref: row.credential_ref,
    tools_json: row.tools_json,
    artifact_json: row.artifact_json,
    enabled: row.enabled,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
fn mcp_server_row_from_entry(entry : McpServerEntry) -> @db.McpServerRow {
  {
    name: entry.name,
    url: entry.url,
    auth_header: entry.auth_header,
    credential_ref: entry.credential_ref,
    tools_json: entry.tools_json,
    artifact_json: entry.artifact_json,
    enabled: entry.enabled,
    created_at: entry.created_at,
    updated_at: entry.updated_at,
  }
}

///|
fn secret_record_from_row(row : @db.SecretRow) -> SecretRecord {
  {
    id: row.id,
    kind: row.kind,
    label: row.label,
    fingerprint: row.fingerprint,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
fn secret_row_from_record(record : SecretRecord) -> @db.SecretRow {
  {
    id: record.id,
    kind: record.kind,
    label: record.label,
    fingerprint: record.fingerprint,
    created_at: record.created_at,
    updated_at: record.updated_at,
  }
}

///|
fn toolhost_record_from_row(row : @db.ToolhostRow) -> ToolhostRecord {
  {
    mode: row.mode,
    url: row.url,
    image: row.image,
    status: row.status,
    detail: row.detail,
    updated_at: row.updated_at,
  }
}

///|
fn toolhost_row_from_record(record : ToolhostRecord) -> @db.ToolhostRow {
  {
    mode: record.mode,
    url: record.url,
    image: record.image,
    status: record.status,
    detail: record.detail,
    updated_at: record.updated_at,
  }
}

// --- providers --------------------------------------------------------------------------

///|
/// All providers in creation order (`created_at ASC, name ASC`). Keeps the SQL adapter's
/// error text.
pub fn list_providers(home : String) -> Result[Array[ProviderEntry], String] {
  match @db.list_providers(home) {
    Ok(rows) => {
      let entries : Array[ProviderEntry] = []
      for row in rows {
        entries.push(provider_entry_from_row(row))
      }
      Ok(entries)
    }
    Err(error) => Err(error)
  }
}

///|
/// One provider by name, or `None`.
pub fn get_provider(
  home : String,
  name : String,
) -> Result[ProviderEntry?, String] {
  match @db.get_provider(home, name) {
    Ok(Some(row)) => Ok(Some(provider_entry_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert or update one provider and return the stored entry. A new row takes
/// `entry.created_at`; an existing row keeps its original `created_at`. When `is_default` is
/// true every other row's default flag is cleared first (the partial unique index allows at
/// most one). A `credential_ref` naming no secret row is refused by the foreign key.
pub fn upsert_provider(
  home : String,
  entry : ProviderEntry,
) -> Result[ProviderEntry, String] {
  match @db.upsert_provider(home, provider_row_from_entry(entry)) {
    Ok(row) => Ok(provider_entry_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Delete a provider. `provider_sessions` rows naming it are removed by the cascade; when
/// the deleted row was the default, the first remaining enabled provider becomes the
/// default. Returns `false` when the provider was already missing.
pub fn delete_provider(
  home : String,
  name : String,
  ts : Int64,
) -> Result[Bool, String] {
  match @db.delete_provider(home, name, ts) {
    Ok(deleted) => Ok(deleted)
    Err(error) => Err(error)
  }
}

///|
/// Make `name` the default provider (it must exist and be enabled) and return the new
/// default entry.
pub fn set_default_provider(
  home : String,
  name : String,
  ts : Int64,
) -> Result[ProviderEntry, String] {
  match @db.set_default_provider(home, name, ts) {
    Ok(row) => Ok(provider_entry_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Reconcile the default flag with the enabled rows and return the default provider's name
/// or `None`.
pub fn ensure_default_provider(
  home : String,
  ts : Int64,
) -> Result[String?, String] {
  match @db.ensure_default_provider(home, ts) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

///|
/// The provider override for a session, or `None` when the session follows the default.
pub fn get_session_provider(
  home : String,
  session : String,
) -> Result[String?, String] {
  match @db.get_session_provider(home, session) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

///|
/// Set or clear a session's provider override. `Some(name)` must name an existing provider;
/// `None` removes the override.
pub fn set_session_provider(
  home : String,
  session : String,
  provider : String?,
) -> Result[Unit, String] {
  match @db.set_session_provider(home, session, provider) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

///|
/// Remove every session override that names `provider` (used when the provider is
/// disabled).
pub fn clear_provider_sessions_for(
  home : String,
  provider : String,
) -> Result[Unit, String] {
  match @db.clear_provider_sessions_for(home, provider) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

// --- MCP servers ------------------------------------------------------------------------

///|
/// All MCP servers in creation order (`created_at ASC, name ASC`).
pub fn list_mcp_servers(home : String) -> Result[Array[McpServerEntry], String] {
  match @db.list_mcp_servers(home) {
    Ok(rows) => {
      let entries : Array[McpServerEntry] = []
      for row in rows {
        entries.push(mcp_server_entry_from_row(row))
      }
      Ok(entries)
    }
    Err(error) => Err(error)
  }
}

///|
/// One MCP server by name, or `None`.
pub fn get_mcp_server(
  home : String,
  name : String,
) -> Result[McpServerEntry?, String] {
  match @db.get_mcp_server(home, name) {
    Ok(Some(row)) => Ok(Some(mcp_server_entry_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert or update one MCP server and return the stored entry. Existing rows keep their
/// `created_at`; the allowlist is managed separately.
pub fn upsert_mcp_server(
  home : String,
  entry : McpServerEntry,
) -> Result[McpServerEntry, String] {
  match @db.upsert_mcp_server(home, mcp_server_row_from_entry(entry)) {
    Ok(row) => Ok(mcp_server_entry_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Delete an MCP server (its allowlist rows cascade). Returns `false` when it was already
/// missing.
pub fn delete_mcp_server(home : String, name : String) -> Result[Bool, String] {
  match @db.delete_mcp_server(home, name) {
    Ok(deleted) => Ok(deleted)
    Err(error) => Err(error)
  }
}

///|
/// One server's session allowlist, sorted; an empty array means every session is allowed.
pub fn list_mcp_server_allowlist(
  home : String,
  server : String,
) -> Result[Array[String], String] {
  match @db.list_mcp_server_allowlist(home, server) {
    Ok(values) => Ok(values)
    Err(error) => Err(error)
  }
}

///|
/// Replace one server's allowlist in one transaction (`None` or an empty array clears it).
pub fn set_mcp_server_allowlist(
  home : String,
  server : String,
  sessions : Array[String]?,
) -> Result[Unit, String] {
  match @db.set_mcp_server_allowlist(home, server, sessions) {
    Ok(value) => Ok(value)
    Err(error) => Err(error)
  }
}

// --- secrets (metadata only) ------------------------------------------------------------

///|
/// All secret metadata in creation order; never a value.
pub fn list_secrets(home : String) -> Result[Array[SecretRecord], String] {
  match @db.list_secrets(home) {
    Ok(rows) => {
      let records : Array[SecretRecord] = []
      for row in rows {
        records.push(secret_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// One secret's metadata by id, or `None`.
pub fn get_secret(home : String, id : String) -> Result[SecretRecord?, String] {
  match @db.get_secret(home, id) {
    Ok(Some(row)) => Ok(Some(secret_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert or update one secret's metadata and return the stored record. The value is never
/// passed here; `fingerprint` is its digest.
pub fn upsert_secret(
  home : String,
  record : SecretRecord,
) -> Result[SecretRecord, String] {
  match @db.upsert_secret(home, secret_row_from_record(record)) {
    Ok(row) => Ok(secret_record_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Every provider and MCP server that references a secret, as `"provider:<name>"` or
/// `"mcp_server:<name>"`; empty means the secret is unreferenced and deletable.
pub fn secret_references(
  home : String,
  id : String,
) -> Result[Array[String], String] {
  match @db.secret_references(home, id) {
    Ok(values) => Ok(values)
    Err(error) => Err(error)
  }
}

///|
/// Delete a secret's metadata. A secret still referenced by a provider or MCP server is
/// refused with an error naming the referencing rows. Returns `false` when it was already
/// missing. Removing the secret file is the caller's job.
pub fn delete_secret(home : String, id : String) -> Result[Bool, String] {
  match @db.delete_secret(home, id) {
    Ok(deleted) => Ok(deleted)
    Err(error) => Err(error)
  }
}

// --- toolhost singleton -----------------------------------------------------------------

///|
/// The stored toolhost state, or `None` before the server has ever recorded one.
pub fn get_toolhost(home : String) -> Result[ToolhostRecord?, String] {
  match @db.get_toolhost(home) {
    Ok(Some(row)) => Ok(Some(toolhost_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert or replace the singleton toolhost row and return the stored record.
pub fn save_toolhost(
  home : String,
  record : ToolhostRecord,
) -> Result[ToolhostRecord, String] {
  match @db.save_toolhost(home, toolhost_row_from_record(record)) {
    Ok(row) => Ok(toolhost_record_from_row(row))
    Err(error) => Err(error)
  }
}

// --- core record loaders (shared with `server/mcp_registry.mbt`) --------------------------

///|
/// Map a provider row to the core-owned record `ProviderControl::from_rows` takes.
fn provider_record_from_row(row : @db.ProviderRow) -> @core.ProviderRecord {
  {
    name: row.name,
    base_url: row.base_url,
    style: row.style,
    api_tags_json: row.api_tags_json,
    anthropic_version: row.anthropic_version,
    credential_ref: row.credential_ref,
    is_default: row.is_default,
    enabled: row.enabled,
  }
}

///|
/// Map an MCP-server row to the core-owned record `McpControl::from_rows` takes.
fn mcp_server_record_from_row(row : @db.McpServerRow) -> @core.McpServerRecord {
  {
    name: row.name,
    url: row.url,
    auth_header: row.auth_header,
    credential_ref: row.credential_ref,
    tools_json: row.tools_json,
    artifact_json: row.artifact_json,
    enabled: row.enabled,
  }
}

///|
/// All providers as core-owned records for the provider control loader. Keeps the SQL
/// adapter's error text (the caller adds its own context prefix).
pub fn list_provider_records(
  home : String,
) -> Result[Array[@core.ProviderRecord], String] {
  match @db.list_providers(home) {
    Ok(rows) => {
      let records : Array[@core.ProviderRecord] = []
      for row in rows {
        records.push(provider_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// Every per-session provider override as `(session, provider)` pairs, ordered by session.
pub fn list_provider_session_overrides(
  home : String,
) -> Result[Array[(String, String)], String] {
  match @db.list_provider_sessions(home) {
    Ok(pairs) => Ok(pairs)
    Err(error) => Err(error)
  }
}

///|
/// All MCP servers as core-owned records for the MCP control loader. Keeps the SQL
/// adapter's error text (the caller adds its own context prefix).
pub fn list_mcp_server_records(
  home : String,
) -> Result[Array[@core.McpServerRecord], String] {
  match @db.list_mcp_servers(home) {
    Ok(rows) => {
      let records : Array[@core.McpServerRecord] = []
      for row in rows {
        records.push(mcp_server_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// Every allowlist row as `(server, session)` pairs, ordered by server then session, so the
/// control loader can build all allowlists from one query.
pub fn list_mcp_server_allowlists(
  home : String,
) -> Result[Array[(String, String)], String] {
  match @db.list_mcp_server_sessions(home) {
    Ok(pairs) => Ok(pairs)
    Err(error) => Err(error)
  }
}
