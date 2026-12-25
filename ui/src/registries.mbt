///|
/// Person-managed registries (ADR 0035, v0.21.0): **Providers**, **MCP servers**, **Skills**
/// and the **Toolhost**, plus their sidebar toggles and write-only credential forms.
///
/// The console is the source of truth for all four; this module only presents what the API
/// answers and forwards what the person asks for:
///
/// - Providers: `GET/POST /api/providers`, `PUT/DELETE /api/providers/{name}`,
///   `POST /api/providers/{name}/default`;
/// - MCP servers: `GET/POST /api/mcp-servers`, `PUT/DELETE /api/mcp-servers/{name}`;
/// - Skills: `GET /api/skills`, `POST /api/skills/import`, `DELETE /api/skills/{name}`;
/// - Toolhost: `GET /api/toolhost`, `POST /api/toolhost/{start,stop,restart}`.
///
/// **Secrets are write-only.** The person types an API key / token into the provider or MCP
/// form, the page sends it as `credential: {label, value}` on that request and never reads,
/// stores, renders or logs the value again; the API only ever answers `has_credential: true`.
/// Editing with the key field blank omits `credential`, which keeps the stored key; typing a
/// new value rotates it.
///
/// Error handling follows the rest of the page: a `401` drops the token and returns to the
/// token form, and any other non-2xx shows the console's own `{"error": ...}` sentence in the
/// notice (or the view's error line for a failed load). Nothing here ranks, recommends,
/// auto-registers or auto-selects anything; the page shows facts and forwards explicit person
/// actions (Freehand).
///
/// The views share the right pane with Tools/Projects/Proposals/Files and the sidebar keeps the
/// session list; CSS lives in `registries_styles.mbt` (one `#luna-css` sheet, no view CSS in
/// `index.html`). Pure helpers are whitebox-tested in `registries_wbtest.mbt`; the wiring is
/// covered by `ui/test/wire.test.mjs`.

// ---------------------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------------------

///|
/// One row of `GET /api/providers` (and the `provider` object returned by create/update).
/// `has_credential` is the only credential fact the API ever sends; `is_default` marks the
/// provider sessions lease when no per-session override is set.
struct ProviderInfo {
  name : String
  base_url : String
  style : String
  api_tags : Array[String]
  /// The Anthropic version header, `""` when the API sent `null`/nothing.
  anthropic_version : String
  has_credential : Bool
  /// Whether the stored credential's value file is usable: `ok`/`missing`/`symlink`/
  /// `not-regular`/`invalid-id`/`no-dir`, or `none` when no credential is configured. A DB
  /// row can outlive its file (DB-only restore); the card must not claim "set" then.
  credential_health : String
  is_default : Bool
  enabled : Bool
}

///|
/// One row of `GET /api/secrets`: metadata only. The value is write-only and never part of
/// any response; `fingerprint` is the sha256 digest the console shows instead.
struct SecretInfo {
  id : String
  kind : String
  label : String
  fingerprint : String
  /// False when the metadata row's value file is missing/unusable (for example after a
  /// DB-only restore); `problem` names the reason (`missing`, `symlink`, ...).
  available : Bool
  problem : String
  created_at : String
  updated_at : String
}

///|
/// One row of `GET /api/mcp-servers`. `tools` is the stored tool list (possibly empty — a
/// server can be stored before discovery); `sessions` is `None` (or an empty list) for every
/// session and `Some(ids)` for an explicit allowlist.
struct McpServerInfo {
  name : String
  url : String
  auth_header : String
  has_credential : Bool
  /// See `ProviderInfo.credential_health`; the MCP card shows a warning when it is not `ok`.
  credential_health : String
  tools : Array[Json]
  /// Stored `artifact` object, compact JSON, or "" when the server has none.
  artifact : String
  enabled : Bool
  sessions : Array[String]?
}

///|
/// One row of `GET /api/skills`. `commit` is the full 40-hex commit the console cloned; the
/// card shows a short form with the full value in the title.
struct SkillInfo {
  name : String
  description : String
  source : String
  source_url : String
  source_ref : String
  commit : String
  enabled : Bool
}

///|
/// `GET /api/toolhost` (and the object returned by start/stop/restart): the managed local
/// toolhost container or the external override. `mode` is `managed` or `external`; `status`
/// is `running`, `stopped`, `failed`, `unsupported` or `external`. `detail` is the console's
/// own sentence (for example why the managed container could not start).
struct ToolhostInfo {
  mode : String
  url : String
  image : String
  status : String
  detail : String
}

// ---------------------------------------------------------------------------------------
// Pure helpers: parsing, labels, request bodies. Whitebox-tested in `registries_wbtest.mbt`.
// ---------------------------------------------------------------------------------------

///|
/// A boolean field with a fallback for a missing/mistyped value (`enabled` defaults to true:
/// an API that omits it means the normal enabled state).
fn json_bool_or(data : Json, key : String, fallback : Bool) -> Bool {
  match json_field(data, key) {
    True => true
    False => false
    _ => fallback
  }
}

///|
/// The rows of a list endpoint: `{<key>: [...]}` per the API, with a bare array tolerated.
fn list_rows(data : Json, key : String) -> Array[Json] {
  match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, key) {
        Array(items) => items
        _ => []
      }
    _ => []
  }
}

///|
/// `GET /api/providers` — `{providers: [...], default: <name>|null}`. `is_default` is read
/// from the row and also derived from the top-level `default` when a row omits it, so both
/// shapes mark exactly one default. A bare array is tolerated.
fn parse_providers(body : String) -> Array[ProviderInfo] {
  let out : Array[ProviderInfo] = []
  let data = parse_json(body)
  let default_name = json_string(data, "default")
  for row in list_rows(data, "providers") {
    let name = json_string(row, "name")
    let has_credential = json_bool(row, "has_credential")
    let health = json_string(row, "credential_health")
    out.push({
      name,
      base_url: json_string(row, "base_url"),
      style: json_string(row, "style"),
      api_tags: parse_provider_tags(row),
      anthropic_version: json_string(row, "anthropic_version"),
      has_credential,
      credential_health: if health != "" {
        health
      } else if has_credential {
        "ok"
      } else {
        "none"
      },
      is_default: json_bool(row, "is_default") ||
      (name != "" && name == default_name),
      enabled: json_bool_or(row, "enabled", true),
    })
  }
  out
}

///|
/// The stored `api_tags` array of a provider row: non-empty strings in order; a missing,
/// null or mistyped field is the empty list.
fn parse_provider_tags(row : Json) -> Array[String] {
  let out : Array[String] = []
  match json_field(row, "api_tags") {
    Array(items) =>
      for item in items {
        match item {
          String(tag) => if tag.trim() != "" { out.push(tag) }
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// The `sessions` field of an MCP server: `None` for `null` (or missing, or a mistyped value —
/// every session), `Some(ids)` for an explicit list. Non-string entries are skipped.
fn parse_mcp_sessions(row : Json) -> Array[String]? {
  match json_field(row, "sessions") {
    Array(items) => {
      let out : Array[String] = []
      for item in items {
        match item {
          String(id) => if id != "" { out.push(id) }
          _ => ()
        }
      }
      Some(out)
    }
    _ => None
  }
}

///|
/// The stored tool list of an MCP server: `[]` when missing or not an array.
fn parse_mcp_tools(row : Json) -> Array[Json] {
  match json_field(row, "tools") {
    Array(items) => items
    _ => []
  }
}

///|
/// One MCP server object (`GET /api/mcp-servers`, a create/update answer or a discovery
/// answer) as the card's view model.
fn mcp_server_from_row(row : Json) -> McpServerInfo {
  let has_credential = json_bool(row, "has_credential")
  let health = json_string(row, "credential_health")
  {
    name: json_string(row, "name"),
    url: json_string(row, "url"),
    auth_header: json_string(row, "auth_header"),
    has_credential,
    credential_health: if health != "" {
      health
    } else if has_credential {
      "ok"
    } else {
      "none"
    },
    tools: parse_mcp_tools(row),
    artifact: parse_mcp_artifact_text(row),
    enabled: json_bool_or(row, "enabled", true),
    sessions: parse_mcp_sessions(row),
  }
}

///|
/// `GET /api/mcp-servers` — `{servers: [...]}` (a bare array is tolerated).
fn parse_mcp_servers(body : String) -> Array[McpServerInfo] {
  let out : Array[McpServerInfo] = []
  let data = parse_json(body)
  for row in list_rows(data, "servers") {
    out.push(mcp_server_from_row(row))
  }
  out
}

///|
/// `POST /api/mcp-servers/{name}/discover` — `{server: {...}, discovered: N}`: the updated
/// server (with its discovered tools) and the count saved. A missing server leaves the count
/// at 0 and the caller falls back to the card's existing facts.
fn parse_mcp_discover(body : String) -> (McpServerInfo?, Int32) {
  let data = parse_json(body)
  let count = json_int(data, "discovered")
  let server = match json_field(data, "server") {
    Object(_) => Some(mcp_server_from_row(json_field(data, "server")))
    _ => None
  }
  (server, count)
}

///|
/// `GET /api/skills` — `{skills: [...]}` (a bare array is tolerated).
fn skill_from_row(row : Json) -> SkillInfo {
  {
    name: json_string(row, "name"),
    description: json_string(row, "description"),
    source: json_string(row, "source"),
    source_url: json_string(row, "source_url"),
    source_ref: json_string(row, "source_ref"),
    commit: json_string(row, "commit"),
    enabled: json_bool_or(row, "enabled", true),
  }
}

///|
fn parse_skills(body : String) -> Array[SkillInfo] {
  let out : Array[SkillInfo] = []
  let data = parse_json(body)
  for row in list_rows(data, "skills") {
    out.push(skill_from_row(row))
  }
  out
}

///|
/// `PUT /api/skills/{name}` and `POST /api/skills/import` — one skill object from the
/// response's `skill` field (a toggle/update answer), or `None` when it is missing.
fn parse_skill_response(body : String) -> SkillInfo? {
  let data = parse_json(body)
  match json_field(data, "skill") {
    Object(_) => Some(skill_from_row(json_field(data, "skill")))
    _ => None
  }
}

///|
/// `POST /api/skills/import` — the names of the skills the console imported, from the
/// response's `imported` array (used for the success notice).
fn parse_imported_names(body : String) -> Array[String] {
  let out : Array[String] = []
  let data = parse_json(body)
  match json_field(data, "imported") {
    Array(items) =>
      for item in items {
        let name = json_string(item, "name")
        if name != "" {
          out.push(name)
        }
      }
    _ => ()
  }
  out
}

///|
/// One toolhost object from a JSON object. Every string field defaults to `""` so a partial
/// answer still renders.
fn toolhost_from_object(data : Json) -> ToolhostInfo {
  {
    mode: json_string(data, "mode"),
    url: json_string(data, "url"),
    image: json_string(data, "image"),
    status: json_string(data, "status"),
    detail: json_string(data, "detail"),
  }
}

///|
/// Does this object carry any direct toolhost field (`mode`/`status`/`url`/`image`/`detail`)?
fn has_toolhost_fields(data : Json) -> Bool {
  match data {
    Object(m) => {
      let mut found = false
      for key in ["mode", "status", "url", "image", "detail"] {
        match m.get(key) {
          Some(String(_)) => found = true
          _ => ()
        }
      }
      found
    }
    _ => false
  }
}

///|
/// A toolhost status answer: the contract sends the fields directly; a `{toolhost: {...}}`
/// wrapper is tolerated when the top level carries no direct fields (and a bare object is
/// still parsed field-by-field). A non-object (or non-JSON body) is `None`.
fn parse_toolhost(body : String) -> ToolhostInfo? {
  let data = parse_json(body)
  match data {
    Object(_) =>
      if has_toolhost_fields(data) {
        Some(toolhost_from_object(data))
      } else {
        match json_field(data, "toolhost") {
          Object(_) => Some(toolhost_from_object(json_field(data, "toolhost")))
          _ => None
        }
      }
    _ => None
  }
}

///|
/// The provider wire-style choices offered by the form: `auto` (let the console/gateway pick),
/// `openai`, `anthropic`. `current` is preserved as an extra option when a stored provider
/// uses a style this UI does not know, so editing never silently rewrites it.
fn provider_style_options(current : String) -> Array[String] {
  let out : Array[String] = ["auto", "openai", "anthropic"]
  if current != "" && !out.contains(current) {
    out.push(current)
  }
  out
}

///|
/// The `<select>` value for a stored style: `""` (auto) and `"auto"` both select `auto`.
fn provider_style_value(style : String) -> String {
  if style == "" {
    "auto"
  } else {
    style
  }
}

///|
fn provider_style_text(style : String) -> String {
  if style == "" {
    "auto"
  } else {
    style
  }
}

///|
/// The provider credential fact: the value itself is never sent or shown, only whether one is
/// stored.
fn credential_problem_text(problem : String) -> String {
  if problem == "missing" {
    "value file missing"
  } else if problem == "symlink" {
    "value file is a symlink"
  } else if problem == "not-regular" {
    "value file is not a regular file"
  } else if problem == "invalid-id" {
    "invalid secret reference"
  } else if problem == "no-dir" {
    "no secret store configured"
  } else if problem == "" || problem == "ok" || problem == "none" {
    ""
  } else {
    "value file unavailable"
  }
}

///|
fn provider_credential_text(has_credential : Bool, health : String) -> String {
  if !has_credential {
    return "API key: not set"
  }
  let problem = credential_problem_text(health)
  if problem == "" {
    "API key: set"
  } else {
    "API key: set (" + problem + ")"
  }
}

///|
/// The MCP credential fact.
fn mcp_credential_text(has_credential : Bool, health : String) -> String {
  if !has_credential {
    return "credential: not set"
  }
  let problem = credential_problem_text(health)
  if problem == "" {
    "credential: set"
  } else {
    "credential: set (" + problem + ")"
  }
}

///|
/// The secret card's value-file fact: a DB metadata row can outlive its value file.
fn secret_store_text(available : Bool, problem : String) -> String {
  if available {
    "value file: ok"
  } else if problem == "missing" {
    "value file: missing"
  } else if problem == "symlink" {
    "value file: symlink (refused)"
  } else if problem == "not-regular" {
    "value file: not a regular file"
  } else if problem == "invalid-id" {
    "value file: invalid secret id"
  } else if problem == "no-dir" {
    "value file: no secret store configured"
  } else {
    "value file: unavailable"
  }
}

///|
/// The MCP auth-header fact; an empty header means the server is called without one.
fn mcp_auth_header_text(auth_header : String) -> String {
  if auth_header == "" {
    "auth header: none (public)"
  } else {
    "auth header: " + auth_header
  }
}

///|
/// The stored tool count on an MCP card.
fn mcp_tools_count_text(count : Int32) -> String {
  if count == 0 {
    "no tools"
  } else if count == 1 {
    "1 tool"
  } else {
    count.to_string() + " tools"
  }
}

///|
/// The comma-joined tool names for a card's title (the stored list is not secret).
fn mcp_tool_names(tools : Array[Json]) -> String {
  let names : Array[String] = []
  for tool in tools {
    let name = json_string(tool, "name")
    if name != "" {
      names.push(name)
    }
  }
  names.join(", ")
}

///|
/// The session allowlist fact: `None` or an empty list means every session (the contract's
/// "no row = all sessions"); a non-empty list names the allowlisted ids.
fn mcp_sessions_text(sessions : Array[String]?) -> String {
  match sessions {
    Some(list) =>
      if list.length() == 0 {
        "all sessions"
      } else {
        "sessions: " + list.join(", ")
      }
    None => "all sessions"
  }
}

///|
/// The form's comma-separated allowlist, split into trimmed non-empty ids, preserving order
/// and dropping duplicates. A blank field is the empty list (all sessions).
fn parse_sessions_text(text : String) -> Array[String] {
  let out : Array[String] = []
  for part in text.split(",") {
    let item = part.trim().to_owned()
    if item != "" && !out.contains(item) {
      out.push(item)
    }
  }
  out
}

///|
/// The allowlist prefill for the MCP edit form: blank for every session.
fn mcp_sessions_text_value(sessions : Array[String]?) -> String {
  match sessions {
    Some(list) => list.join(", ")
    None => ""
  }
}

///|
/// The message shown when the optional tools JSON is not a valid tool list.
fn mcp_tools_error_text() -> String {
  "tools must be a JSON array of objects, each with a non-empty \"name\" (or leave the box blank)"
}

///|
/// Validate the optional MCP tools textarea client-side. Blank means `[]` (a server stored
/// before discovery). Otherwise it must parse as a JSON array whose every entry is an object
/// with a non-empty string `name`; other keys (`description`, `inputSchema`, ...) pass through
/// untouched to the console, which does its own validation. Returns the array as `Json` so the
/// request body carries exactly what the person typed.
fn parse_mcp_tools_text(text : String) -> Result[Json, String] {
  let trimmed = text.trim().to_owned()
  if trimmed == "" {
    return Ok(Json::array([]))
  }
  let parsed : Json = @json.parse(trimmed) catch {
    _ => return Err(mcp_tools_error_text())
  }
  match parsed {
    Array(items) => {
      let out : Array[Json] = []
      for item in items {
        match item {
          Object(m) =>
            match m.get("name") {
              Some(String(name)) =>
                if name.trim().length() > 0 {
                  out.push(item)
                } else {
                  return Err(mcp_tools_error_text())
                }
              _ => return Err(mcp_tools_error_text())
            }
          _ => return Err(mcp_tools_error_text())
        }
      }
      Ok(Json::array(out))
    }
    _ => Err(mcp_tools_error_text())
  }
}

///|
/// The tools textarea prefill for the MCP edit form: blank when there are no stored tools,
/// otherwise the compact JSON array.
fn mcp_tools_text_value(tools : Array[Json]) -> String {
  if tools.length() == 0 {
    ""
  } else {
    Json::array(tools).stringify()
  }
}

///|
/// The stored artifact object on a server row as compact JSON, or "" when absent (the API
/// sends `null` or omits it). Only an object is accepted; anything else is treated as none.
fn parse_mcp_artifact_text(row : Json) -> String {
  match json_field(row, "artifact") {
    Object(_) => json_field(row, "artifact").stringify()
    _ => ""
  }
}

///|
fn mcp_artifact_error_text() -> String {
  "artifact must be a JSON object (or leave the box blank)"
}

///|
/// Validate the optional artifact JSON textarea client-side. Blank means no artifact; a
/// non-blank value must parse as a JSON object. The console validates its fields.
fn parse_mcp_artifact_text_value(text : String) -> Result[Json?, String] {
  let trimmed = text.trim().to_owned()
  if trimmed == "" {
    return Ok(None)
  }
  let parsed : Json = @json.parse(trimmed) catch {
    _ => return Err(mcp_artifact_error_text())
  }
  match parsed {
    Object(_) => Ok(Some(parsed))
    _ => Err(mcp_artifact_error_text())
  }
}

///|
/// The provider card's `api_tags` fact.
fn provider_tags_text(tags : Array[String]) -> String {
  if tags.length() == 0 {
    "api tags: none"
  } else {
    "api tags: " + tags.join(", ")
  }
}

///|
/// The provider card's `anthropic_version` fact.
fn provider_anthropic_version_text(version : String) -> String {
  if version == "" {
    "anthropic version: not set"
  } else {
    "anthropic version: " + version
  }
}

///|
/// The message for a malformed api-tags field.
fn api_tags_error_text() -> String {
  "api_tags must be a comma-separated list of tags or a JSON array of non-empty strings (at most 32)"
}

///|
/// Parse the provider form's api-tags text: a comma-separated list (`fast, long-context`) or
/// a JSON array of non-empty strings (`["fast","long-context"]`). Blank is the empty list.
fn parse_api_tags_text(text : String) -> Result[Array[String], String] {
  let trimmed = text.trim().to_owned()
  if trimmed == "" {
    return Ok([])
  }
  let out : Array[String] = []
  if trimmed.has_prefix("[") || trimmed.has_prefix("{") {
    let parsed : Json = @json.parse(trimmed) catch {
      _ => return Err(api_tags_error_text())
    }
    match parsed {
      Array(items) =>
        for item in items {
          match item {
            String(value) => {
              let tag = value.trim().to_owned()
              if tag == "" {
                return Err(api_tags_error_text())
              }
              out.push(tag)
            }
            _ => return Err(api_tags_error_text())
          }
        }
      _ => return Err(api_tags_error_text())
    }
  } else {
    for part in trimmed.split(",") {
      let tag = part.trim().to_owned()
      if tag != "" {
        out.push(tag)
      }
    }
  }
  if out.length() > 32 {
    return Err(api_tags_error_text())
  }
  Ok(out)
}

///|
/// The edit-form prefill for api tags: the comma-separated form (blank when none).
fn provider_tags_text_value(tags : Array[String]) -> String {
  tags.join(", ")
}

///|
/// `GET /api/secrets` — `{secrets: [...]}` (a bare array is tolerated). Metadata only; the
/// console never sends a value.
fn parse_secrets(body : String) -> Array[SecretInfo] {
  let out : Array[SecretInfo] = []
  let data = parse_json(body)
  for row in list_rows(data, "secrets") {
    out.push({
      id: json_string(row, "id"),
      kind: json_string(row, "kind"),
      label: json_string(row, "label"),
      fingerprint: json_string(row, "fingerprint"),
      available: json_bool_or(row, "available", true),
      problem: json_string(row, "problem"),
      created_at: time_field_text(row, "created_at"),
      updated_at: time_field_text(row, "updated_at"),
    })
  }
  out
}

///|
/// The id of the secret a `POST /api/secrets` response created (`{secret: {id, ...}}`), for
/// the success notice; empty when the response did not carry one.
fn parse_created_secret_id(body : String) -> String {
  let data = parse_json(body)
  match json_field(data, "secret") {
    Object(_) => json_string(json_field(data, "secret"), "id")
    _ => ""
  }
}

///|
/// The short fingerprint shown on a secret selector option (the full fingerprint stays on the
/// Secrets card).
fn secret_short_fingerprint(fingerprint : String) -> String {
  if fingerprint.length() > 12 {
    fingerprint[:12].to_owned() + "…"
  } else {
    fingerprint
  }
}

///|
/// One secret selector option label: metadata only (never a value). The id is included so two
/// secrets with the same label stay distinguishable.
fn secret_option_label(secret : SecretInfo) -> String {
  let named = if secret.label == "" {
    secret.id
  } else {
    secret.label + " (" + secret.id + ")"
  }
  named +
  " · " +
  secret.kind +
  " · " +
  secret_short_fingerprint(secret.fingerprint)
}

///|
/// The options of a stored-secret `<select>`: a placeholder/empty-state first, then each
/// secret by id with its metadata label.
fn secret_select_options(
  secrets : Array[SecretInfo],
) -> Array[(String, String)] {
  let out : Array[(String, String)] = [
    (
      "",
      if secrets.length() == 0 {
        "No stored secrets yet — create one in the Secrets view"
      } else {
        "Select a stored secret"
      },
    ),
  ]
  for secret in secrets {
    out.push((secret.id, secret_option_label(secret)))
  }
  out
}

///|
/// The credential selectors' options: on add only entering a new value or referencing an
/// existing secret; on edit keeping the current credential is the default, and clearing is
/// offered only when the provider/server actually has a stored credential.
fn credential_mode_options(
  is_edit : Bool,
  has_credential : Bool,
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  if is_edit {
    out.push(("keep", "Keep current credential (leave the key blank)"))
  }
  out.push(("new", "Enter a new key / token"))
  out.push(("existing", "Use an existing secret (GET /api/secrets)"))
  if is_edit && has_credential {
    out.push(("clear", "Clear the stored credential"))
  }
  out
}

///|
/// The mutually-exclusive credential fields for a provider/MCP create/update body:
/// `credential: {label, value}` (inline), `credential_ref: "sec_..."` (existing secret),
/// `credential: null` (clear), or no field (keep / none). The first matching mode wins; the
/// caller has already validated the mode with `credential_validation_error`.
fn credential_body_fields(
  mode : String,
  key : String,
  secret_id : String,
  label : String,
) -> Array[(String, Json)] {
  let out : Array[(String, Json)] = []
  let trimmed_key = key.trim().to_owned()
  if mode == "clear" {
    out.push(("credential", Json::null()))
  } else if mode == "existing" {
    if secret_id != "" {
      out.push(("credential_ref", Json::string(secret_id)))
    }
  } else if trimmed_key != "" {
    out.push(("credential", credential_json(label, trimmed_key)))
  }
  out
}

///|
/// Validate the credential-mode choice before any request is sent. `mode == "new"` on an edit
/// requires a typed value (the default edit mode is `keep`, which keeps a blank field as
/// "keep the stored credential"); `existing` requires a selected secret id; `clear` is only
/// meaningful for an edit of something that has a credential. Empty string means valid.
fn credential_validation_error(
  mode : String,
  key : String,
  secret_id : String,
  is_edit : Bool,
  has_credential : Bool,
  noun : String,
) -> String {
  if mode == "new" && is_edit && key.trim() == "" {
    "Enter a new " + noun + ", or choose Keep current credential."
  } else if mode == "existing" && secret_id == "" {
    "Select an existing secret, or choose another credential option."
  } else if mode == "clear" && (!is_edit || !has_credential) {
    "There is no stored " + noun + " to clear."
  } else {
    ""
  }
}

///|
/// A write-only credential object for a provider/MCP create or update request. The value is
/// sent to the console and never read back; `label` is the metadata label the console stores
/// with the secret.
fn credential_json(label : String, value : String) -> Json {
  let entries : Array[(String, Json)] = [
    ("label", Json::string(label)),
    ("value", Json::string(value)),
  ]
  Json::object(Map::Map(entries))
}

///|
/// `POST /api/providers` body: `{name, base_url, style, api_tags, enabled, anthropic_version?,
/// credential?, make_default?}`. A blank anthropic version is omitted on create (use `null` on
/// update to clear); the credential is the one mutually-exclusive field chosen by the form
/// (`credential`/`credential_ref`/omitted/`credential: null`); `make_default` only when ticked.
fn provider_create_body(
  name : String,
  base_url : String,
  style : String,
  api_key : String,
  make_default : Bool,
  enabled~ : Bool = true,
  api_tags~ : Array[String] = [],
  anthropic_version~ : String = "",
  credential_mode~ : String = "auto",
  secret_id~ : String = "",
) -> String {
  let entries : Array[(String, Json)] = [
    ("name", Json::string(name)),
    ("base_url", Json::string(base_url)),
    ("style", Json::string(style)),
  ]
  let tag_rows : Array[Json] = []
  for tag in api_tags {
    tag_rows.push(Json::string(tag))
  }
  entries.push(("api_tags", Json::array(tag_rows)))
  entries.push(("enabled", Json::boolean(enabled)))
  let version = anthropic_version.trim().to_owned()
  if version != "" {
    entries.push(("anthropic_version", Json::string(version)))
  }
  for
    pair in credential_body_fields(
      credential_mode, api_key, secret_id, "API key",
    ) {
    entries.push(pair)
  }
  if make_default {
    entries.push(("make_default", Json::boolean(true)))
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// `PUT /api/providers/{name}` body: `{base_url, style, api_tags, enabled, anthropic_version,
/// credential?}`. A blank anthropic-version field is sent as `null` to clear it; the
/// credential follows the form's mutually-exclusive choice.
fn provider_update_body(
  base_url : String,
  style : String,
  api_key : String,
  enabled~ : Bool = true,
  api_tags~ : Array[String] = [],
  anthropic_version~ : String = "",
  credential_mode~ : String = "auto",
  secret_id~ : String = "",
) -> String {
  let entries : Array[(String, Json)] = [
    ("base_url", Json::string(base_url)),
    ("style", Json::string(style)),
  ]
  let tag_rows : Array[Json] = []
  for tag in api_tags {
    tag_rows.push(Json::string(tag))
  }
  entries.push(("api_tags", Json::array(tag_rows)))
  entries.push(("enabled", Json::boolean(enabled)))
  let version = anthropic_version.trim().to_owned()
  entries.push(
    (
      "anthropic_version",
      if version == "" {
        Json::null()
      } else {
        Json::string(version)
      },
    ),
  )
  for
    pair in credential_body_fields(
      credential_mode, api_key, secret_id, "API key",
    ) {
    entries.push(pair)
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// The `sessions` value of an MCP create/update body: `null` (every session) or the explicit
/// allowlist. An empty list is sent as `null` — the contract treats both as "all sessions".
fn mcp_sessions_json(sessions : Array[String]) -> Json {
  if sessions.length() == 0 {
    Json::null()
  } else {
    let rows : Array[Json] = []
    for id in sessions {
      rows.push(Json::string(id))
    }
    Json::array(rows)
  }
}

///|
/// The shared MCP body builder: `{url, auth_header, tools, artifact?, sessions, enabled,
/// credential?}`. Create adds `name`; update omits it and targets `/api/mcp-servers/{name}`.
/// `artifact` is only included when the form carried one (an object) or cleared one (null), so
/// existing requests without artifact metadata keep their exact body.
fn mcp_body(
  name : String?,
  url : String,
  auth_header : String,
  api_key : String,
  tools : Json,
  sessions : Array[String],
  enabled : Bool,
  credential_mode~ : String = "auto",
  secret_id~ : String = "",
  artifact~ : Json? = None,
) -> String {
  let entries : Array[(String, Json)] = []
  match name {
    Some(value) => entries.push(("name", Json::string(value)))
    None => ()
  }
  entries.push(("url", Json::string(url)))
  entries.push(("auth_header", Json::string(auth_header)))
  entries.push(("tools", tools))
  match artifact {
    Some(value) => entries.push(("artifact", value))
    None => ()
  }
  entries.push(("sessions", mcp_sessions_json(sessions)))
  entries.push(("enabled", Json::boolean(enabled)))
  for
    pair in credential_body_fields(
      credential_mode, api_key, secret_id, "Token / credential",
    ) {
    entries.push(pair)
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// `POST /api/mcp-servers` body.
fn mcp_create_body(
  name : String,
  url : String,
  auth_header : String,
  api_key : String,
  tools : Json,
  sessions : Array[String],
  enabled : Bool,
  credential_mode~ : String = "auto",
  secret_id~ : String = "",
  artifact~ : Json? = None,
) -> String {
  mcp_body(
    Some(name),
    url,
    auth_header,
    api_key,
    tools,
    sessions,
    enabled,
    credential_mode~,
    secret_id~,
    artifact~,
  )
}

///|
/// `PUT /api/mcp-servers/{name}` body: the same fields without `name`; every field is sent so
/// the form's state (including an emptied allowlist or tools list) is what the console stores.
fn mcp_update_body(
  url : String,
  auth_header : String,
  api_key : String,
  tools : Json,
  sessions : Array[String],
  enabled : Bool,
  credential_mode~ : String = "auto",
  secret_id~ : String = "",
  artifact~ : Json? = None,
) -> String {
  mcp_body(
    None,
    url,
    auth_header,
    api_key,
    tools,
    sessions,
    enabled,
    credential_mode~,
    secret_id~,
    artifact~,
  )
}

///|
/// `POST /api/skills/import` body: `{url, ref?, name?}` — blank optional fields are omitted so
/// the console applies its own default (repository default branch / every skill in the repo).
fn skill_update_body(enabled : Bool) -> String {
  if enabled {
    "{\"enabled\":true}"
  } else {
    "{\"enabled\":false}"
  }
}

///|
fn skill_import_body(url : String, git_ref : String, name : String) -> String {
  let entries : Array[(String, Json)] = [("url", Json::string(url))]
  if git_ref != "" {
    entries.push(("ref", Json::string(git_ref)))
  }
  if name != "" {
    entries.push(("name", Json::string(name)))
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// The skill's code source: `git <url>` plus `@ <ref>` when the repository had an explicit
/// ref. A missing source/url falls back to what the API sent (or "unknown").
fn skill_source_text(skill : SkillInfo) -> String {
  let source = if skill.source == "" { "unknown" } else { skill.source }
  if skill.source_url == "" {
    source
  } else if skill.source_ref != "" {
    source + " " + skill.source_url + " @ " + skill.source_ref
  } else {
    source + " " + skill.source_url
  }
}

///|
/// The full commit as the API sends it (40 hex), shortened for the card to its first 8
/// characters; empty stays empty so the view can say "commit unknown".
fn short_commit(commit : String) -> String {
  if commit.length() <= 8 {
    commit
  } else {
    commit.clamped_view(end=8).to_owned()
  }
}

///|
/// The card's commit line: `commit <short>` (the full 40-hex value is the span's title).
fn skill_commit_text(commit : String) -> String {
  if commit == "" {
    "commit unknown"
  } else {
    "commit " + short_commit(commit)
  }
}

///|
/// The skill card's description line: the imported description, or "No description" when the
/// SKILL.md described nothing.
fn skill_description_text(description : String) -> String {
  if description.trim() == "" {
    "No description"
  } else {
    description
  }
}

///|
/// The success notice for a Git import: the names the console actually imported, with a
/// singular/plural noun. "no skills were imported" is the fact when the answer's `imported`
/// list is empty.
fn imported_skills_text(
  names : Array[String],
  updated~ : Bool = false,
) -> String {
  let verb = if updated { "updated" } else { "imported" }
  if names.length() == 0 {
    if updated {
      "no skills were updated"
    } else {
      "no skills were imported"
    }
  } else if names.length() == 1 {
    verb + " 1 skill: " + names[0]
  } else {
    verb + " " + names.length().to_string() + " skills: " + names.join(", ")
  }
}

///|
/// Replace the matching skill row in place (from a toggle/update response); append it when
/// the list did not have it. Leaves `skills_loaded` and the view state untouched, so a
/// background refresh cannot race the in-place update.
fn replace_skill(
  list : Array[SkillInfo],
  updated : SkillInfo,
) -> Array[SkillInfo] {
  let out : Array[SkillInfo] = []
  let mut found = false
  for item in list {
    if item.name == updated.name {
      out.push(updated)
      found = true
    } else {
      out.push(item)
    }
  }
  if !found {
    out.push(updated)
  }
  out
}

///|
/// A toolhost action's error phrase: `could not <what> ...`.
fn toolhost_action_what(action : String) -> String {
  if action == "start" {
    "start the toolhost"
  } else if action == "stop" {
    "stop the toolhost"
  } else if action == "restart" {
    "restart the toolhost"
  } else {
    action
  }
}

///|
/// The toolhost status label: the API's word, or `unknown` when it sent none.
fn toolhost_status_text(status : String) -> String {
  if status == "" {
    "unknown"
  } else {
    status
  }
}

///|
/// The badge tone for a toolhost status: running = ok, starting = warn, failed = danger,
/// everything else (stopped, unsupported, external) = muted.
fn toolhost_status_tone(status : String) -> String {
  if status == "running" {
    "ok"
  } else if status == "starting" {
    "warn"
  } else if status == "failed" {
    "danger"
  } else {
    "muted"
  }
}

///|
/// The toolhost mode fact: the API's word, or `unknown`.
fn toolhost_mode_text(mode : String) -> String {
  if mode == "" {
    "unknown"
  } else {
    mode
  }
}

///|
/// The toolhost URL fact; a missing URL is shown as `not set` rather than an empty line.
fn toolhost_url_text(url : String) -> String {
  if url == "" {
    "url: not set"
  } else {
    "url: " + url
  }
}

///|
/// The toolhost image fact.
fn toolhost_image_text(image : String) -> String {
  if image == "" {
    "image: not set"
  } else {
    "image: " + image
  }
}

///|
/// Whether the console manages the toolhost. `None` (status not loaded yet) is treated as not
/// manageable so Start/Stop/Restart stay disabled until the mode is known; `external` is the
/// `LIMES_TOOLHOST_URL` override the console does not start or stop.
fn toolhost_managed(info : ToolhostInfo?) -> Bool {
  match info {
    Some(value) => value.mode != "external"
    None => false
  }
}

///|
/// Start is available only for a managed toolhost that is not already running or starting.
fn toolhost_can_start(info : ToolhostInfo?, busy : Bool) -> Bool {
  if busy || !toolhost_managed(info) {
    return false
  }
  match info {
    Some(value) => value.status != "running" && value.status != "starting"
    None => false
  }
}

///|
/// Stop is available only for a running/starting managed toolhost.
fn toolhost_can_stop(info : ToolhostInfo?, busy : Bool) -> Bool {
  if busy || !toolhost_managed(info) {
    return false
  }
  match info {
    Some(value) => value.status == "running" || value.status == "starting"
    None => false
  }
}

///|
/// Restart is available for any managed toolhost (it is the recovery action for a stopped or
/// failed one).
fn toolhost_can_restart(info : ToolhostInfo?, busy : Bool) -> Bool {
  !busy && toolhost_managed(info)
}

///|
/// The Start button's title: why it is disabled or what it does.
fn toolhost_start_title(info : ToolhostInfo?, busy : Bool) -> String {
  if busy {
    "A toolhost request is already in flight"
  } else {
    match info {
      None => "Toolhost status is not loaded yet; Refresh first"
      Some(value) =>
        if value.mode == "external" {
          "This is an external toolhost (LIMES_TOOLHOST_URL); the console does not manage it"
        } else if value.status == "running" {
          "The managed toolhost is already running"
        } else if value.status == "starting" {
          "The managed toolhost is already starting"
        } else {
          "Start the managed toolhost container on the console network"
        }
    }
  }
}

///|
/// The Stop button's title.
fn toolhost_stop_title(info : ToolhostInfo?, busy : Bool) -> String {
  if busy {
    "A toolhost request is already in flight"
  } else {
    match info {
      None => "Toolhost status is not loaded yet; Refresh first"
      Some(value) =>
        if value.mode == "external" {
          "This is an external toolhost (LIMES_TOOLHOST_URL); the console does not manage it"
        } else if value.status == "running" || value.status == "starting" {
          "Stop the managed toolhost container"
        } else {
          "The managed toolhost is not running"
        }
    }
  }
}

///|
/// The Restart button's title.
fn toolhost_restart_title(info : ToolhostInfo?, busy : Bool) -> String {
  if busy {
    "A toolhost request is already in flight"
  } else {
    match info {
      None => "Toolhost status is not loaded yet; Refresh first"
      Some(value) =>
        if value.mode == "external" {
          "This is an external toolhost (LIMES_TOOLHOST_URL); the console does not manage it"
        } else {
          "Restart the managed toolhost container"
        }
    }
  }
}

///|
/// The result of a toolhost start/stop/restart: the notice text and whether it is a
/// confirmation (`true`) or a soft failure (`false`). The console answers `200` with
/// `status: failed`/`unsupported` and a `detail` sentence when the container could not be
/// started; that is reported as an error, never as success, and the detail is shown in the view.
fn toolhost_result_text(action : String, info : ToolhostInfo) -> (String, Bool) {
  if info.status == "failed" || info.status == "unsupported" {
    let detail = if info.detail != "" {
      info.detail
    } else {
      toolhost_status_text(info.status)
    }
    (toolhost_action_what(action) + " did not succeed: " + detail, false)
  } else if info.status == "running" {
    ("toolhost is running", true)
  } else if info.status == "stopped" {
    ("toolhost stopped", true)
  } else if info.status == "starting" {
    ("toolhost is starting", true)
  } else if info.status == "external" {
    (
      "toolhost is external (LIMES_TOOLHOST_URL); the console does not manage it",
      true,
    )
  } else {
    ("toolhost " + toolhost_status_text(info.status), true)
  }
}

///|
/// The `could not <what> (HTTP <status>): <console sentence>` error line shared by every
/// registry action. The console's own `{"error": ...}` sentence is shown verbatim.
fn registry_error_text(what : String, status : Int32, body : String) -> String {
  "could not " + what + " (HTTP " + status.to_string() + "): " + api_error(body)
}

///|
/// The network-failure line shared by every registry action.
fn registry_network_text(what : String, message : String) -> String {
  "could not " + what + ": " + message
}

// ---------------------------------------------------------------------------------------
// App state: open/close, load, forms, actions
// ---------------------------------------------------------------------------------------

///|
/// Hide the four registry views (opening Tools/Files/Projects/Proposals or selecting a session
/// closes them). Loaded data stays until the next open, which refreshes from the API.
fn App::close_registry_views(self : App) -> Unit {
  self.show_providers.set(false)
  self.show_mcp.set(false)
  self.show_skills.set(false)
  self.show_toolhost.set(false)
  self.show_secrets.set(false)
  self.show_retention.set(false)
  self.reset_retention_confirm()
}

///|
/// Forget every registry view, list, form draft and in-flight marker (disconnect / token
/// rejection).
fn App::reset_registries_state(self : App) -> Unit {
  self.close_registry_views()
  self.providers.set([])
  self.providers_loaded.set(false)
  self.providers_loading.set(false)
  self.providers_error.set("")
  self.provider_acting.set("")
  self.provider_form_open.set(false)
  self.provider_editing.set("")
  self.provider_name.val = ""
  self.provider_base.val = ""
  self.provider_style.val = "auto"
  self.provider_key.val = ""
  self.provider_make_default.set(false)
  self.provider_enabled.set(true)
  self.provider_api_tags.val = ""
  self.provider_anthropic_version.val = ""
  self.provider_cred_mode.set("new")
  self.provider_secret_id.set("")
  self.provider_editing_has_credential.set(false)
  self.mcp_servers.set([])
  self.mcp_loaded.set(false)
  self.mcp_loading.set(false)
  self.mcp_error.set("")
  self.mcp_acting.set("")
  self.mcp_form_open.set(false)
  self.mcp_editing.set("")
  self.mcp_name.val = ""
  self.mcp_url.val = ""
  self.mcp_auth_header.val = "authorization"
  self.mcp_key.val = ""
  self.mcp_tools.val = ""
  self.mcp_artifact.val = ""
  self.mcp_sessions_text.val = ""
  self.mcp_enabled.set(true)
  self.mcp_cred_mode.set("new")
  self.mcp_secret_id.set("")
  self.mcp_editing_has_credential.set(false)
  self.mcp_editing_has_artifact.set(false)
  self.skills.set([])
  self.skills_loaded.set(false)
  self.skills_loading.set(false)
  self.skills_error.set("")
  self.skills_acting.set("")
  self.skill_url.val = ""
  self.skill_ref.val = ""
  self.skill_name.val = ""
  self.skill_editing.set("")
  self.toolhost.set(None)
  self.toolhost_loaded.set(false)
  self.toolhost_loading.set(false)
  self.toolhost_error.set("")
  self.toolhost_acting.set("")
  self.reset_secrets_state()
  self.reset_retention_state()
  self.reset_session_provider()
  self.reset_session_provider_choices()
}

// --- providers ---------------------------------------------------------------------------

///|
fn App::clear_provider_form(self : App) -> Unit {
  self.provider_form_open.set(false)
  self.provider_editing.set("")
  self.provider_name.val = ""
  self.provider_base.val = ""
  self.provider_style.val = "auto"
  self.provider_key.val = ""
  self.provider_make_default.set(false)
  self.provider_enabled.set(true)
  self.provider_api_tags.val = ""
  self.provider_anthropic_version.val = ""
  self.provider_cred_mode.set("new")
  self.provider_secret_id.set("")
  self.provider_editing_has_credential.set(false)
}

///|
/// Open the Providers view (closing Files/Tools/Projects/Proposals and the other registry
/// views) and load the current list.
fn App::open_providers(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_providers.set(true)
  self.provider_form_open.set(false)
  self.provider_editing.set("")
  self.load_providers()
}

///|
/// The sidebar's Providers button: open the view, or close it when already open.
fn App::toggle_providers(self : App) -> Unit {
  if self.show_providers.get() {
    self.show_providers.set(false)
    return
  }
  self.open_providers()
}

///|
/// `GET /api/providers` — the provider list (`{providers, default}`). A 401 returns to the
/// token form; any other failure is shown in the view's error line (Refresh retries).
fn App::load_providers(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.providers_loading.get() {
    return
  }
  self.providers_loading.set(true)
  self.providers_error.set("")
  request(
    "GET",
    "/api/providers",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.providers_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.providers.set(parse_providers(reply))
        self.providers_loaded.set(true)
        self.providers_error.set("")
        return
      }
      self.providers_error.set(
        registry_error_text("load providers", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.providers_loading.set(false)
      self.providers_error.set(registry_network_text("load providers", message))
    },
  )
}

///|
/// Open the "Add provider" form with blank fields (`auto` style, no key, not default).
fn App::open_provider_add(self : App) -> Unit {
  self.clear_provider_form()
  self.provider_style.val = "auto"
  self.provider_cred_mode.set("new")
  self.provider_enabled.set(true)
  self.provider_form_open.set(true)
  self.request_focus("provider-name")
}

///|
/// Open the edit form for a provider, prefilled with its name/base URL/style. The API key
/// field is always blank: the stored value is write-only and never read back.
fn App::open_provider_edit(self : App, name : String) -> Unit {
  for provider in self.providers.get() {
    if provider.name == name {
      // Set the drafts before the editing signal: the form's dynamic value getters read
      // that signal, so they must see the new provider's drafts when it fires.
      self.provider_name.val = provider.name
      self.provider_base.val = provider.base_url
      self.provider_style.val = provider_style_value(provider.style)
      self.provider_key.val = ""
      self.provider_make_default.set(false)
      self.provider_enabled.set(provider.enabled)
      self.provider_api_tags.val = provider_tags_text_value(provider.api_tags)
      self.provider_anthropic_version.val = provider.anthropic_version
      self.provider_secret_id.set("")
      self.provider_editing_has_credential.set(provider.has_credential)
      self.provider_cred_mode.set("keep")
      self.provider_editing.set(name)
      self.provider_form_open.set(true)
      self.request_focus("provider-base-url")
      return
    }
  }
}

///|
/// Close the provider form, discard its drafts and return focus to the Add button.
fn App::close_provider_form(self : App) -> Unit {
  self.clear_provider_form()
  self.request_focus("provider-add")
}

///|
/// Save the provider form: `POST /api/providers` for an add, `PUT /api/providers/{name}` for
/// an edit. The key field is sent as a write-only `credential` only when non-blank; a blank
/// field on edit keeps the stored key. Success clears the form, announces the result and
/// reloads the list; a refusal keeps the typed values and shows the console's sentence.
fn App::save_provider(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.provider_acting.get() != "" {
    return
  }
  let editing = self.provider_editing.get()
  let is_edit = editing != ""
  let name = self.provider_name.val.trim().to_owned()
  let base_url = self.provider_base.val.trim().to_owned()
  let style = self.provider_style.val.trim().to_owned()
  let key = self.provider_key.val.trim().to_owned()
  let cred_mode = self.provider_cred_mode.get()
  let secret_id = self.provider_secret_id.get()
  let enabled = self.provider_enabled.get()
  let tags = match parse_api_tags_text(self.provider_api_tags.val) {
    Ok(value) => value
    Err(message) => {
      self.say(message)
      return
    }
  }
  let anthropic_version = self.provider_anthropic_version.val.trim().to_owned()
  let credential_error = credential_validation_error(
    cred_mode,
    key,
    secret_id,
    is_edit,
    self.provider_editing_has_credential.get(),
    "API key",
  )
  if credential_error != "" {
    self.say(credential_error)
    return
  }
  if !is_edit && name == "" {
    self.say("Provider name is required.")
    return
  }
  if base_url == "" {
    self.say("Provider base URL is required.")
    return
  }
  let method_ = if is_edit { "PUT" } else { "POST" }
  let path = if is_edit {
    "/api/providers/" + encode_component(editing)
  } else {
    "/api/providers"
  }
  let payload = if is_edit {
    provider_update_body(
      base_url,
      style,
      key,
      enabled~,
      api_tags=tags,
      anthropic_version~,
      credential_mode=cred_mode,
      secret_id~,
    )
  } else {
    provider_create_body(
      name,
      base_url,
      style,
      key,
      self.provider_make_default.get(),
      enabled~,
      api_tags=tags,
      anthropic_version~,
      credential_mode=cred_mode,
      secret_id~,
    )
  }
  let label = if is_edit { editing } else { name }
  self.provider_acting.set("save")
  self.clear_notice()
  request(
    method_,
    path,
    token,
    Some(payload),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 || status == 201 {
        self.clear_provider_form()
        self.request_focus("provider-add")
        self.say(
          "provider \"" +
          label +
          "\" " +
          (if is_edit { "updated" } else { "added" }),
          ok=true,
        )
        self.session_provider_choices_loaded.set(false)
        if self.selected.get() != "" {
          // The selected session's override may have been cleared (disable) or changed;
          // re-read it so the detail control never shows a provider the lease ignores.
          self.load_session_provider(self.selected.get())
          self.load_session_provider_choices()
        }
        self.load_providers()
        return
      }
      self.say(registry_error_text("save the provider", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      self.say(registry_network_text("save the provider", message))
    },
  )
}

///|
/// `DELETE /api/providers/{name}` — remove a provider and reload the list. Success announces
/// the removal; a refusal (404/409/...) shows the console's sentence and keeps the card.
fn App::delete_provider(self : App, name : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.provider_acting.get() != "" {
    return
  }
  self.provider_acting.set("delete:" + name)
  self.clear_notice()
  request(
    "DELETE",
    "/api/providers/" + encode_component(name),
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 204 || status == 200 {
        if self.provider_editing.get() == name {
          self.clear_provider_form()
        }
        self.say("provider \"" + name + "\" deleted", ok=true)
        self.session_provider_choices_loaded.set(false)
        if self.selected.get() != "" {
          // Deleting cascades the provider's overrides; re-read the selected session's
          // effective override so the detail control becomes "default" immediately.
          self.load_session_provider(self.selected.get())
          self.load_session_provider_choices()
        }
        self.load_providers()
        return
      }
      self.say(
        registry_error_text("delete provider \"" + name + "\"", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      self.say(
        registry_network_text("delete provider \"" + name + "\"", message),
      )
    },
  )
}

///|
/// `POST /api/providers/{name}/default` (no body) — make a provider the default sessions
/// lease. Success announces it and reloads the list so the badge and the disabled Set default
/// button move together; a refusal shows the console's sentence.
fn App::set_default_provider(self : App, name : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.provider_acting.get() != "" {
    return
  }
  self.provider_acting.set("default:" + name)
  self.clear_notice()
  request(
    "POST",
    "/api/providers/" + encode_component(name) + "/default",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 || status == 204 {
        self.say("provider \"" + name + "\" is now the default", ok=true)
        self.load_providers()
        return
      }
      self.say(
        registry_error_text(
          "set the default provider to \"" + name + "\"",
          status,
          reply,
        ),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.provider_acting.set("")
      self.say(
        registry_network_text(
          "set the default provider to \"" + name + "\"",
          message,
        ),
      )
    },
  )
}

// --- MCP servers -------------------------------------------------------------------------

///|
fn App::clear_mcp_form(self : App) -> Unit {
  self.mcp_form_open.set(false)
  self.mcp_editing.set("")
  self.mcp_name.val = ""
  self.mcp_url.val = ""
  self.mcp_auth_header.val = "authorization"
  self.mcp_key.val = ""
  self.mcp_tools.val = ""
  self.mcp_artifact.val = ""
  self.mcp_sessions_text.val = ""
  self.mcp_enabled.set(true)
  self.mcp_cred_mode.set("new")
  self.mcp_secret_id.set("")
  self.mcp_editing_has_credential.set(false)
  self.mcp_editing_has_artifact.set(false)
}

///|
/// Open the MCP view and load `/api/mcp-servers`.
fn App::open_mcp(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_mcp.set(true)
  self.mcp_form_open.set(false)
  self.mcp_editing.set("")
  self.load_mcp()
}

///|
/// The sidebar's MCP button.
fn App::toggle_mcp(self : App) -> Unit {
  if self.show_mcp.get() {
    self.show_mcp.set(false)
    return
  }
  self.open_mcp()
}

///|
/// `GET /api/mcp-servers` — the server list. A 401 returns to the token form; any other
/// failure is shown in the view's error line (Refresh retries).
fn App::load_mcp(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.mcp_loading.get() {
    return
  }
  self.mcp_loading.set(true)
  self.mcp_error.set("")
  request(
    "GET",
    "/api/mcp-servers",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.mcp_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.mcp_servers.set(parse_mcp_servers(reply))
        self.mcp_loaded.set(true)
        self.mcp_error.set("")
        return
      }
      self.mcp_error.set(registry_error_text("load MCP servers", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.mcp_loading.set(false)
      self.mcp_error.set(registry_network_text("load MCP servers", message))
    },
  )
}

///|
/// Open the "Add MCP server" form: blank fields, `authorization` as the default auth header,
/// no tools (a server can be stored before discovery), no allowlist (all sessions), enabled.
fn App::open_mcp_add(self : App) -> Unit {
  self.clear_mcp_form()
  self.mcp_cred_mode.set("new")
  self.mcp_form_open.set(true)
  self.request_focus("mcp-name")
}

///|
/// Open the edit form for an MCP server, prefilled with its URL, auth header, stored tools
/// JSON, allowlist and enabled flag. The token/credential field stays blank (write-only).
fn App::open_mcp_edit(self : App, name : String) -> Unit {
  for server in self.mcp_servers.get() {
    if server.name == name {
      // Drafts first, then the signals that drive the form's dynamic getters.
      self.mcp_name.val = server.name
      self.mcp_url.val = server.url
      self.mcp_auth_header.val = server.auth_header
      self.mcp_key.val = ""
      self.mcp_tools.val = mcp_tools_text_value(server.tools)
      self.mcp_artifact.val = server.artifact
      self.mcp_sessions_text.val = mcp_sessions_text_value(server.sessions)
      self.mcp_enabled.set(server.enabled)
      self.mcp_secret_id.set("")
      self.mcp_editing_has_credential.set(server.has_credential)
      self.mcp_editing_has_artifact.set(server.artifact != "")
      self.mcp_cred_mode.set("keep")
      self.mcp_editing.set(name)
      self.mcp_form_open.set(true)
      self.request_focus("mcp-url")
      return
    }
  }
}

///|
/// Close the MCP form and discard its drafts.
fn App::close_mcp_form(self : App) -> Unit {
  self.clear_mcp_form()
  self.request_focus("mcp-add")
}

///|
/// Save the MCP form: `POST /api/mcp-servers` for an add, `PUT /api/mcp-servers/{name}` for
/// an edit. The optional tools textarea is validated client-side first (blank = `[]`; a bad
/// list shows the validation sentence and sends nothing); the allowlist is a comma list
/// (blank = all sessions); the secret is sent as a write-only `credential` only when non-blank
/// (blank on edit keeps the stored one). Success clears the form, announces the result and
/// reloads the list; a refusal keeps the typed values and shows the console's sentence.
fn App::save_mcp(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.mcp_acting.get() != "" {
    return
  }
  let editing = self.mcp_editing.get()
  let is_edit = editing != ""
  let name = self.mcp_name.val.trim().to_owned()
  let url = self.mcp_url.val.trim().to_owned()
  let auth_header = self.mcp_auth_header.val.trim().to_owned()
  let key = self.mcp_key.val.trim().to_owned()
  let cred_mode = self.mcp_cred_mode.get()
  let secret_id = self.mcp_secret_id.get()
  let credential_error = credential_validation_error(
    cred_mode,
    key,
    secret_id,
    is_edit,
    self.mcp_editing_has_credential.get(),
    "token",
  )
  if credential_error != "" {
    self.say(credential_error)
    return
  }
  if !is_edit && name == "" {
    self.say("MCP server name is required.")
    return
  }
  if url == "" {
    self.say("MCP server URL is required.")
    return
  }
  let tools = match parse_mcp_tools_text(self.mcp_tools.val) {
    Ok(value) => value
    Err(message) => {
      self.say(message)
      return
    }
  }
  let artifact : Json? = match
    parse_mcp_artifact_text_value(self.mcp_artifact.val) {
    Ok(value) =>
      match value {
        Some(_) => value
        None =>
          // Clearing an existing artifact on edit sends null; a blank new server omits it.
          if is_edit && self.mcp_editing_has_artifact.get() {
            Some(Json::null())
          } else {
            None
          }
      }
    Err(message) => {
      self.say(message)
      return
    }
  }
  let sessions = parse_sessions_text(self.mcp_sessions_text.val)
  let enabled = self.mcp_enabled.get()
  let method_ = if is_edit { "PUT" } else { "POST" }
  let path = if is_edit {
    "/api/mcp-servers/" + encode_component(editing)
  } else {
    "/api/mcp-servers"
  }
  let payload = if is_edit {
    mcp_update_body(
      url,
      auth_header,
      key,
      tools,
      sessions,
      enabled,
      credential_mode=cred_mode,
      secret_id~,
      artifact~,
    )
  } else {
    mcp_create_body(
      name,
      url,
      auth_header,
      key,
      tools,
      sessions,
      enabled,
      credential_mode=cred_mode,
      secret_id~,
      artifact~,
    )
  }
  let label = if is_edit { editing } else { name }
  self.mcp_acting.set("save")
  self.clear_notice()
  request(
    method_,
    path,
    token,
    Some(payload),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 || status == 201 {
        self.clear_mcp_form()
        self.request_focus("mcp-add")
        self.say(
          "MCP server \"" +
          label +
          "\" " +
          (if is_edit { "updated" } else { "added" }),
          ok=true,
        )
        self.load_mcp()
        return
      }
      self.say(registry_error_text("save the MCP server", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      self.say(registry_network_text("save the MCP server", message))
    },
  )
}

///|
/// `POST /api/mcp-servers/{name}/discover` — ask the saved MCP server for its live
/// `tools/list` and save the discovered tools. Success updates the card in place from the
/// answer and announces the count; a refusal/network error is shown in the console's words
/// and leaves the stored tools untouched. 401 returns to the token form.
fn App::discover_mcp(self : App, name : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.mcp_acting.get() != "" {
    return
  }
  self.mcp_acting.set("discover:" + name)
  self.clear_notice()
  request(
    "POST",
    "/api/mcp-servers/" + encode_component(name) + "/discover",
    token,
    Some("{}"),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let (updated, count) = parse_mcp_discover(reply)
        match updated {
          Some(server) => {
            let next : Array[McpServerInfo] = []
            for row in self.mcp_servers.get() {
              if row.name == server.name {
                next.push(server)
              } else {
                next.push(row)
              }
            }
            self.mcp_servers.set(next)
          }
          None => ()
        }
        self.say(
          "discovered " +
          count.to_string() +
          " tool(s) for MCP server \"" +
          name +
          "\"",
          ok=true,
        )
        return
      }
      self.say(
        registry_error_text(
          "discover tools for the MCP server \"" + name + "\"",
          status,
          reply,
        ),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      self.say(
        registry_network_text(
          "discover tools for the MCP server \"" + name + "\"",
          message,
        ),
      )
    },
  )
}

///|
/// `DELETE /api/mcp-servers/{name}` — remove a server and reload the list.
fn App::delete_mcp(self : App, name : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.mcp_acting.get() != "" {
    return
  }
  self.mcp_acting.set("delete:" + name)
  self.clear_notice()
  request(
    "DELETE",
    "/api/mcp-servers/" + encode_component(name),
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 204 || status == 200 {
        if self.mcp_editing.get() == name {
          self.clear_mcp_form()
        }
        self.say("MCP server \"" + name + "\" deleted", ok=true)
        self.load_mcp()
        return
      }
      self.say(
        registry_error_text(
          "delete the MCP server \"" + name + "\"",
          status,
          reply,
        ),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.mcp_acting.set("")
      self.say(
        registry_network_text("delete the MCP server \"" + name + "\"", message),
      )
    },
  )
}

// --- skills ------------------------------------------------------------------------------

///|
/// Open the Skills view (and load `/api/skills`). The import form's drafts are kept unless a
/// previous action submitted or reset them.
fn App::open_skills(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_skills.set(true)
  self.load_skills()
}

///|
/// The sidebar's Skills button.
fn App::toggle_skills(self : App) -> Unit {
  if self.show_skills.get() {
    self.show_skills.set(false)
    return
  }
  self.open_skills()
}

///|
/// `GET /api/skills` — the imported skill list. A 401 returns to the token form; any other
/// failure is shown in the view's error line (Refresh retries).
fn App::load_skills(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.skills_loading.get() {
    return
  }
  self.skills_loading.set(true)
  self.skills_error.set("")
  request(
    "GET",
    "/api/skills",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.skills_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.skills.set(parse_skills(reply))
        self.skills_loaded.set(true)
        self.skills_error.set("")
        return
      }
      self.skills_error.set(registry_error_text("load skills", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.skills_loading.set(false)
      self.skills_error.set(registry_network_text("load skills", message))
    },
  )
}

///|
/// `POST /api/skills/import {url, ref?, name?}` — clone the Git repository and import its
/// skill directories. The button reads "Importing…" and the view says cloning may take a few
/// seconds while the request runs. Success clears the form, announces which skills were
/// imported and reloads the list; a refusal keeps the typed URL/ref/name and shows the
/// console's sentence (including a Git/token error).
fn App::import_skills(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.skills_acting.get() != "" {
    return
  }
  let url = self.skill_url.val.trim().to_owned()
  let git_ref = self.skill_ref.val.trim().to_owned()
  let name = self.skill_name.val.trim().to_owned()
  if url == "" {
    self.say("Skills repository URL is required.")
    return
  }
  self.skills_acting.set("import")
  self.clear_notice()
  request(
    "POST",
    "/api/skills/import",
    token,
    Some(skill_import_body(url, git_ref, name)),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      if status == 401 {
        self.skills_acting.set("")
        self.reject_token()
        return
      }
      if status == 201 || status == 200 {
        let imported = parse_imported_names(reply)
        let was_update = self.skill_editing.get() != ""
        // Clear the drafts before the acting signal: the field getters read that signal.
        self.skill_url.val = ""
        self.skill_ref.val = ""
        self.skill_name.val = ""
        self.skill_editing.set("")
        self.skills_acting.set("")
        self.say(imported_skills_text(imported, updated=was_update), ok=true)
        self.load_skills()
        return
      }
      self.skills_acting.set("")
      self.say(registry_error_text("import skills", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.skills_acting.set("")
      self.say(registry_network_text("import skills", message))
    },
  )
}

///|
/// `DELETE /api/skills/{name}` — remove a skill record and its directory, then reload.
fn App::delete_skill(self : App, name : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.skills_acting.get() != "" {
    return
  }
  self.skills_acting.set("delete:" + name)
  self.clear_notice()
  request(
    "DELETE",
    "/api/skills/" + encode_component(name),
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.skills_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 204 || status == 200 {
        // Deleting the skill the import form is updating must leave update mode too;
        // otherwise the form stays prefilled for a skill that no longer exists.
        if self.skill_editing.get() == name {
          self.cancel_skill_update()
        }
        self.say("skill \"" + name + "\" deleted", ok=true)
        self.load_skills()
        return
      }
      self.say(
        registry_error_text("delete skill \"" + name + "\"", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.skills_acting.set("")
      self.say(registry_network_text("delete skill \"" + name + "\"", message))
    },
  )
}

///|
/// `PUT /api/skills/{name} {enabled}` — enable or disable one skill. The card is updated in
/// place from the returned `{skill}` (no list reload), so another card's draft/state is not
/// disturbed; 401 returns to the token form, other failures show the console sentence.
fn App::toggle_skill(self : App, name : String, enable : Bool) -> Unit {
  let token = self.token.get()
  if token == "" || self.skills_acting.get() != "" {
    return
  }
  self.skills_acting.set("toggle:" + name)
  self.clear_notice()
  request(
    "PUT",
    "/api/skills/" + encode_component(name),
    token,
    Some(skill_update_body(enable)),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.skills_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        match parse_skill_response(reply) {
          Some(updated) => {
            self.skills.set(replace_skill(self.skills.get(), updated))
            self.say(
              "skill \"" +
              name +
              "\" " +
              (if updated.enabled { "enabled" } else { "disabled" }),
              ok=true,
            )
          }
          None => {
            self.say("skill \"" + name + "\" updated", ok=true)
            self.load_skills()
          }
        }
        return
      }
      self.say(
        registry_error_text(
          (if enable { "enable" } else { "disable" }) +
          " skill \"" +
          name +
          "\"",
          status,
          reply,
        ),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.skills_acting.set("")
      self.say(
        registry_network_text(
          (if enable { "enable" } else { "disable" }) +
          " skill \"" +
          name +
          "\"",
          message,
        ),
      )
    },
  )
}

///|
/// Prefill the import form from an existing skill and switch it to update mode (the same
/// import endpoint replaces the skill; the form warns that re-importing replaces it).
fn App::begin_skill_update(self : App, skill : SkillInfo) -> Unit {
  if self.skills_acting.get() != "" {
    return
  }
  self.skill_url.val = skill.source_url
  self.skill_ref.val = skill.source_ref
  self.skill_name.val = skill.name
  self.skill_editing.set(skill.name)
  self.clear_notice()
}

///|
/// Leave update mode and clear the prefilled drafts.
fn App::cancel_skill_update(self : App) -> Unit {
  self.skill_url.val = ""
  self.skill_ref.val = ""
  self.skill_name.val = ""
  self.skill_editing.set("")
}

// --- toolhost ----------------------------------------------------------------------------

///|
/// Open the Toolhost view and load `GET /api/toolhost`.
fn App::open_toolhost(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_toolhost.set(true)
  self.toolhost_error.set("")
  self.load_toolhost()
}

///|
/// The sidebar's Toolhost button.
fn App::toggle_toolhost(self : App) -> Unit {
  if self.show_toolhost.get() {
    self.show_toolhost.set(false)
    return
  }
  self.open_toolhost()
}

///|
/// `GET /api/toolhost` — the managed/external toolhost status. The previous status stays on
/// screen while a refresh is in flight; a failure keeps it and shows the error line (Refresh
/// retries). A 401 returns to the token form.
fn App::load_toolhost(self : App, then_proposals~ : Bool = false) -> Unit {
  let token = self.token.get()
  if token == "" || self.toolhost_loading.get() {
    if then_proposals && self.show_proposals.get() {
      self.proposal_refresh_pending.val = true
    }
    return
  }
  self.toolhost_loading.set(true)
  self.toolhost_error.set("")
  request(
    "GET",
    "/api/toolhost",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.toolhost_loading.set(false)
      if status == 401 {
        self.proposal_refresh_pending.val = false
        self.reject_token()
        return
      }
      if status == 200 {
        match parse_toolhost(reply) {
          Some(info) => {
            self.toolhost.set(Some(info))
            self.toolhost_loaded.set(true)
            self.toolhost_error.set("")
          }
          None =>
            self.toolhost_error.set(
              "could not read toolhost status: unexpected response",
            )
        }
        self.finish_proposal_toolhost_refresh(then_proposals)
        return
      }
      self.toolhost_error.set(
        registry_error_text("load toolhost status", status, reply),
      )
      self.finish_proposal_toolhost_refresh(then_proposals)
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.toolhost_loading.set(false)
      self.toolhost_error.set(
        registry_network_text("load toolhost status", message),
      )
      self.finish_proposal_toolhost_refresh(then_proposals)
    },
  )
}

///|
/// `POST /api/toolhost/{start|stop|restart}` — ask the console to start, stop or restart the
/// managed container. The button reads "Starting…"/"Stopping…"/"Restarting…" while the request
/// runs. The console answers `200` with the toolhost object; a soft failure (`status: failed`/
/// `unsupported` with a `detail`) is announced as an error and shown in the view, never as
/// success. Success applies the returned status, announces it and reloads `GET /api/toolhost`
/// so a `starting` state settles to the real one.
fn App::toolhost_action(self : App, action : String) -> Unit {
  let token = self.token.get()
  if token == "" ||
    self.toolhost_acting.get() != "" ||
    self.toolhost_loading.get() {
    return
  }
  if action != "start" && action != "stop" && action != "restart" {
    return
  }
  self.toolhost_acting.set(action)
  self.clear_notice()
  request(
    "POST",
    "/api/toolhost/" + action,
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.toolhost_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        match parse_toolhost(reply) {
          Some(info) => {
            let (text, ok) = toolhost_result_text(action, info)
            self.toolhost.set(Some(info))
            self.toolhost_loaded.set(true)
            self.toolhost_error.set("")
            self.say(text, ok~)
          }
          None => self.say("toolhost " + action + " requested", ok=true)
        }
        self.load_toolhost()
        return
      }
      self.say(registry_error_text(toolhost_action_what(action), status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.toolhost_acting.set("")
      self.say(registry_network_text(toolhost_action_what(action), message))
    },
  )
}

// ---------------------------------------------------------------------------------------
// Providers view
// ---------------------------------------------------------------------------------------

///|
/// The provider wire-style row: a labelled `<select>` with `auto`, `openai` and `anthropic`
/// (plus an unknown stored style so editing never rewrites it). The selected value follows
/// the editing signal + the style Ref, so switching which provider is edited re-prefills it.
fn provider_style_row(app : App) -> DomNode {
  form_select_row(
    "provider-style",
    "Wire style",
    fn() {
      let _ = app.provider_editing.get()
      provider_style_options(app.provider_style.val)
    },
    fn() {
      let _ = app.provider_editing.get()
      app.provider_style.val
    },
    fn() { app.provider_acting.get() == "save" },
    fn(value) { app.provider_style.val = value },
  )
}

///|
/// One provider card: name, default/disabled badges, base URL, style, credential state (never
/// the value) and Edit / Set default / Delete actions. The default provider's Set default
/// button is disabled; all actions disable while a provider request is in flight. Each
/// reactive read is inside a text/attribute callback so the card stays in place.
fn provider_card(app : App, index : Int32, provider : ProviderInfo) -> DomNode {
  let busy = fn() {
    app.provider_acting.get() != "" || app.providers_loading.get()
  }
  let deleting = fn() { app.provider_acting.get() == "delete:" + provider.name }
  let defaulting = fn() {
    app.provider_acting.get() == "default:" + provider.name
  }
  let head : Array[DomNode] = []
  if provider.is_default {
    head.push(
      span(
        id="provider-default-" + index.to_string(),
        class=registry_badge_class("accent"),
      ) <| [
        text("default"),
      ],
    )
  }
  if !provider.enabled {
    head.push(
      span(
        id="provider-disabled-" + index.to_string(),
        class=registry_badge_class("muted"),
      ) <| [
        text("disabled"),
      ],
    )
  }
  let children : Array[DomNode] = [
    card_head(provider.name, head),
    span(id="provider-url-" + index.to_string(), class=registry_url_class()) <| [
      text(provider.base_url),
    ],
    div(class=registry_facts_class()) <| [
      span(
        id="provider-style-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text("style: " + provider_style_text(provider.style)),
      ],
      span(
        id="provider-credential-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(
          provider_credential_text(
            provider.has_credential,
            provider.credential_health,
          ),
        ),
      ],
      span(id="provider-tags-" + index.to_string(), class=registry_fact_class()) <| [
        text(provider_tags_text(provider.api_tags)),
      ],
      span(
        id="provider-anthropic-version-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(provider_anthropic_version_text(provider.anthropic_version)),
      ],
    ],
    div(class=registry_actions_class()) <| [
      action_button(
        "provider-edit-" + index.to_string(),
        download_button_class(),
        fn() { "Edit" },
        busy,
        fn() { app.open_provider_edit(provider.name) },
        title=fn() { "Edit this provider's base URL, wire style or API key" },
      ),
      action_button(
        "provider-default-action-" + index.to_string(),
        download_button_class(),
        fn() { action_label(defaulting(), "Set default", "Setting…") },
        fn() { busy() || provider.is_default || !provider.enabled },
        fn() { app.set_default_provider(provider.name) },
        title=fn() {
          if provider.is_default {
            "This provider is already the default"
          } else if !provider.enabled {
            "Enable this provider before making it the default"
          } else {
            "Make this provider the default for sessions without an override"
          }
        },
      ),
      action_button(
        "provider-delete-" + index.to_string(),
        delete_button_class(),
        fn() { action_label(deleting(), "Delete", "Deleting…") },
        busy,
        fn() { app.delete_provider(provider.name) },
        title=fn() {
          "Delete this provider and its stored credential reference"
        },
      ),
    ],
  ]
  list_card(
    "provider-" + index.to_string(),
    registry_card_class(provider.is_default),
    provider.name,
    [
      ("data-default", if provider.is_default { "true" } else { "false" }),
      ("data-enabled", if provider.enabled { "true" } else { "false" }),
    ],
    children,
  )
}

///|
/// The credential-mode selector shared by the provider and MCP forms (keep / new / existing /
/// clear, as applicable). Choosing `existing` triggers a fresh `GET /api/secrets` through the
/// caller's `on_change`.
fn credential_mode_row(
  id : String,
  is_edit : () -> Bool,
  has_credential : () -> Bool,
  mode : () -> String,
  disabled : () -> Bool,
  on_change : (String) -> Unit,
) -> DomNode {
  form_select_labeled_row(
    id,
    "Credential",
    fn() { credential_mode_options(is_edit(), has_credential()) },
    mode,
    disabled,
    on_change,
  )
}

///|
/// The stored-secret selector shared by the provider and MCP forms. Options come from the
/// shared `GET /api/secrets` metadata list; the value (never sent by the API) is not shown.
fn stored_secret_row(
  app : App,
  id : String,
  secret_id : () -> String,
  disabled : () -> Bool,
  on_change : (String) -> Unit,
) -> DomNode {
  form_select_labeled_row(
    id,
    "Stored secret",
    fn() { secret_select_options(app.secrets.get()) },
    secret_id,
    fn() { disabled() || app.secrets_loading.get() },
    on_change,
  )
}

///|
/// The provider add/edit form. Editing prefills name (disabled), base URL, style, api tags,
/// anthropic version and enabled; the API key field is always empty and write-only. Adding
/// offers "Make default". Save/Cancel disable while a request is in flight. Values read the
/// editing signal + the draft Refs, so an edit switch re-prefills while typing does not
/// repaint.
fn provider_form(app : App) -> DomNode {
  let is_edit = fn() { app.provider_editing.get() != "" }
  let saving = fn() { app.provider_acting.get() == "save" }
  let busy = fn() {
    app.provider_acting.get() != "" || app.providers_loading.get()
  }
  let key_placeholder = fn() {
    if is_edit() {
      "Leave blank to keep the current key"
    } else {
      "API key (optional; stored write-only)"
    }
  }
  let key_hint = fn() {
    if is_edit() {
      "The stored API key is never shown. Leave the key blank to keep it; enter a new value to replace it."
    } else {
      "The API key is write-only: the console stores it and never returns or displays it."
    }
  }
  let children : Array[DomNode] = [
    form_title("provider-form-title", fn() {
      if is_edit() {
        "Edit provider"
      } else {
        "Add provider"
      }
    }),
    form_field(
      "provider-name",
      "text",
      fn() { "Provider name (e.g. magpie)" },
      fn() {
        let _ = app.provider_editing.get()
        app.provider_name.val
      },
      fn() { is_edit() || saving() },
      "Provider name",
      fn(value) { app.provider_name.val = value },
    ),
    form_field(
      "provider-base-url",
      "text",
      fn() { "https://api.example.com/v1" },
      fn() {
        let _ = app.provider_editing.get()
        app.provider_base.val
      },
      saving,
      "Provider base URL",
      fn(value) { app.provider_base.val = value },
    ),
    provider_style_row(app),
    credential_mode_row(
      "provider-cred-mode",
      is_edit,
      fn() { app.provider_editing_has_credential.get() },
      fn() { app.provider_cred_mode.get() },
      saving,
      fn(value) {
        app.provider_cred_mode.set(value)
        if value == "existing" {
          app.load_secrets()
        }
      },
    ),
    show(
      fn() {
        let mode = app.provider_cred_mode.get()
        mode == "new" || mode == "keep"
      },
      fn() {
        form_field(
          "provider-api-key",
          "password",
          key_placeholder,
          fn() {
            let _ = app.provider_editing.get()
            app.provider_key.val
          },
          saving,
          "API key (write-only)",
          fn(value) { app.provider_key.val = value },
          autocomplete="off",
        )
      },
    ),
    show(fn() { app.provider_cred_mode.get() == "existing" }, fn() {
      fragment([
        stored_secret_row(
          app,
          "provider-secret",
          fn() { app.provider_secret_id.get() },
          saving,
          fn(value) { app.provider_secret_id.set(value) },
        ),
        state_hint(
          "provider-secret-loading",
          fn() { app.secrets_loading.get() },
          fn() { "Loading secrets…" },
        ),
        error_hint("provider-secret-error", fn() { app.secrets_error.get() }),
      ])
    }),
    form_checkbox_row(
      "provider-enabled",
      fn() { app.provider_enabled.get() },
      saving,
      "Enabled",
      "Enabled",
      fn(value) {
        app.provider_enabled.set(value)
        if !value {
          app.provider_make_default.set(false)
        }
      },
    ),
    form_field(
      "provider-api-tags",
      "text",
      fn() { "fast, long-context (or [\"fast\",\"long-context\"])" },
      fn() {
        let _ = app.provider_editing.get()
        app.provider_api_tags.val
      },
      saving,
      "Provider API tags (optional)",
      fn(value) { app.provider_api_tags.val = value },
    ),
    form_field(
      "provider-anthropic-version",
      "text",
      fn() { "Anthropic version header (optional; blank clears on edit)" },
      fn() {
        let _ = app.provider_editing.get()
        app.provider_anthropic_version.val
      },
      saving,
      "Provider Anthropic version (optional)",
      fn(value) { app.provider_anthropic_version.val = value },
    ),
    show(fn() { !is_edit() }, fn() {
      form_checkbox_row(
        "provider-make-default",
        fn() { app.provider_make_default.get() && app.provider_enabled.get() },
        fn() { saving() || !app.provider_enabled.get() },
        "Make default",
        "Make default",
        fn(value) { app.provider_make_default.set(value) },
      )
    }),
    form_actions([
      action_button(
        "provider-save",
        create_button_class(),
        fn() {
          if saving() {
            "Saving…"
          } else if is_edit() {
            "Save changes"
          } else {
            "Add provider"
          }
        },
        busy,
        fn() { app.save_provider() },
      ),
      action_button(
        "provider-cancel",
        cancel_button_class(),
        fn() { "Cancel" },
        saving,
        fn() { app.close_provider_form() },
      ),
    ]),
    form_hint("provider-key-hint", key_hint),
    form_hint("provider-lease-hint", fn() {
      "A provider can be saved without a key, but a session cannot lease it until a credential is added; a keyless provider cannot serve model calls."
    }),
  ]
  form_shell("provider-form", children)
}

///|
/// The right pane's Providers view: header (count, Add provider, Refresh, Close), the
/// write-only hint, loading/empty/error/list states and the add/edit form. The session list,
/// notice and connection banner stay around it. Lists and forms are separate reactive
/// regions, so registry signal changes update them in place instead of replacing the view.
fn providers_view(app : App) -> DomNode {
  let list = fn() { app.providers.get() }
  let loading = fn() { app.providers_loading.get() }
  let loaded = fn() { app.providers_loaded.get() }
  let error = fn() { app.providers_error.get() }
  let acting = fn() { app.provider_acting.get() }
  let form_open = fn() { app.provider_form_open.get() }
  let busy = fn() { acting() != "" || loading() }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    show(fn() { !form_open() }, fn() {
      action_button(
        "provider-add",
        create_button_class(),
        fn() { "Add provider" },
        busy,
        fn() { app.open_provider_add() },
      )
    }),
    action_button(
      "providers-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() != "" },
      fn() { app.load_providers() },
    ),
    action_button(
      "providers-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_providers.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "Providers",
      "providers-count",
      fn() { list().length().to_string() },
      actions,
    ),
    p(id="providers-hint", class=registry_hint_class()) <| [
      text(
        "Providers are the model endpoints sessions can use; each session's gateway leases the default provider (or a per-session override). API keys are write-only: the console stores them and never shows them again.",
      ),
    ],
    error_hint("providers-error", error),
    state_hint(
      "providers-loading",
      fn() { error() == "" && (!loaded() || (loading() && !has_rows())) },
      fn() { "Loading providers…" },
    ),
    state_hint(
      "providers-empty",
      fn() { error() == "" && loaded() && !has_rows() },
      fn() {
        "No providers yet. Add one below; without a provider, sessions cannot lease a model endpoint."
      },
    ),
    registry_list(
      "providers",
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(provider, index) { provider_card(app, index, provider) },
    ),
    show(form_open, fn() { provider_form(app) }),
  ]
  pane_frame("providers-view", registry_view_class("providers-view"), children)
}

// ---------------------------------------------------------------------------------------
// MCP servers view
// ---------------------------------------------------------------------------------------

///|
/// One MCP server card: name, enabled/disabled badge, URL, auth header, credential state (never
/// the value), tool count (with the stored tool names in the title), session allowlist and
/// Edit/Delete actions. An empty tool list is a valid stored server ("no tools").
fn mcp_card(app : App, index : Int32, server : McpServerInfo) -> DomNode {
  let busy = fn() { app.mcp_acting.get() != "" || app.mcp_loading.get() }
  let deleting = fn() { app.mcp_acting.get() == "delete:" + server.name }
  let discovering = fn() { app.mcp_acting.get() == "discover:" + server.name }
  let tool_title = mcp_tool_names(server.tools)
  let children : Array[DomNode] = [
    card_head(server.name, [
      span(
        id="mcp-enabled-" + index.to_string(),
        class=registry_badge_class(if server.enabled { "ok" } else { "muted" }),
      ) <| [
        text(if server.enabled { "enabled" } else { "disabled" }),
      ],
    ]),
    span(id="mcp-url-" + index.to_string(), class=registry_url_class()) <| [
      text(server.url),
    ],
    div(class=registry_facts_class()) <| [
      span(
        id="mcp-auth-header-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(mcp_auth_header_text(server.auth_header)),
      ],
      span(
        id="mcp-credential-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(
          mcp_credential_text(server.has_credential, server.credential_health),
        ),
      ],
      span(
        id="mcp-tools-count-" + index.to_string(),
        class=registry_fact_class(),
        dyn_attrs=[("title", attr_static(tool_title))],
      ) <| [
        text(mcp_tools_count_text(server.tools.length())),
      ],
      span(id="mcp-sessions-" + index.to_string(), class=registry_fact_class()) <| [
        text(mcp_sessions_text(server.sessions)),
      ],
    ],
    div(class=registry_actions_class()) <| [
      action_button(
        "mcp-discover-" + index.to_string(),
        download_button_class(),
        fn() { action_label(discovering(), "Discover tools", "Discovering…") },
        busy,
        fn() { app.discover_mcp(server.name) },
        title=fn() {
          "Ask this MCP server for its live tools/list and save the discovered tools"
        },
      ),
      action_button(
        "mcp-edit-" + index.to_string(),
        download_button_class(),
        fn() { "Edit" },
        busy,
        fn() { app.open_mcp_edit(server.name) },
        title=fn() {
          "Edit this MCP server's URL, auth, tools, allowlist, enabled state or token"
        },
      ),
      action_button(
        "mcp-delete-" + index.to_string(),
        delete_button_class(),
        fn() { action_label(deleting(), "Delete", "Deleting…") },
        busy,
        fn() { app.delete_mcp(server.name) },
        title=fn() {
          "Delete this MCP server and its stored credential reference"
        },
      ),
    ],
  ]
  list_card(
    "mcp-" + index.to_string(),
    registry_card_class(false),
    server.name,
    [("data-enabled", if server.enabled { "true" } else { "false" })],
    children,
  )
}

///|
/// The MCP add/edit form: name (disabled on edit), URL, auth header (default `authorization`,
/// blank = public), write-only token/credential, optional tools JSON, optional sessions
/// allowlist (comma list, blank = all), enabled checkbox. Editing prefills everything except
/// the credential, which is never read back. Values read the editing signal + the draft Refs.
fn mcp_form(app : App) -> DomNode {
  let is_edit = fn() { app.mcp_editing.get() != "" }
  let saving = fn() { app.mcp_acting.get() == "save" }
  let busy = fn() { app.mcp_acting.get() != "" || app.mcp_loading.get() }
  let key_placeholder = fn() {
    if is_edit() {
      "Leave blank to keep the current token"
    } else {
      "Token / credential (optional; stored write-only)"
    }
  }
  let key_hint = fn() {
    if is_edit() {
      "The stored token is never shown. Leave it blank to keep it; enter a new value to replace it."
    } else {
      "The token is write-only: the console stores it and never returns or displays it."
    }
  }
  let children : Array[DomNode] = [
    form_title("mcp-form-title", fn() {
      if is_edit() {
        "Edit MCP server"
      } else {
        "Add MCP server"
      }
    }),
    form_field(
      "mcp-name",
      "text",
      fn() { "Server name (e.g. search)" },
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_name.val
      },
      fn() { is_edit() || saving() },
      "MCP server name",
      fn(value) { app.mcp_name.val = value },
    ),
    form_field(
      "mcp-url",
      "text",
      fn() { "https://mcp.example.com/mcp" },
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_url.val
      },
      saving,
      "MCP server URL",
      fn(value) { app.mcp_url.val = value },
    ),
    form_field(
      "mcp-auth-header",
      "text",
      fn() { "authorization (blank = public, no auth header)" },
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_auth_header.val
      },
      saving,
      "MCP auth header",
      fn(value) { app.mcp_auth_header.val = value },
    ),
    credential_mode_row(
      "mcp-cred-mode",
      is_edit,
      fn() { app.mcp_editing_has_credential.get() },
      fn() { app.mcp_cred_mode.get() },
      saving,
      fn(value) {
        app.mcp_cred_mode.set(value)
        if value == "existing" {
          app.load_secrets()
        }
      },
    ),
    show(
      fn() {
        let mode = app.mcp_cred_mode.get()
        mode == "new" || mode == "keep"
      },
      fn() {
        form_field(
          "mcp-api-key",
          "password",
          key_placeholder,
          fn() {
            let _ = app.mcp_editing.get()
            app.mcp_key.val
          },
          saving,
          "MCP token / credential (write-only)",
          fn(value) { app.mcp_key.val = value },
          autocomplete="off",
        )
      },
    ),
    show(fn() { app.mcp_cred_mode.get() == "existing" }, fn() {
      fragment([
        stored_secret_row(
          app,
          "mcp-secret",
          fn() { app.mcp_secret_id.get() },
          saving,
          fn(value) { app.mcp_secret_id.set(value) },
        ),
        state_hint("mcp-secret-loading", fn() { app.secrets_loading.get() }, fn() {
          "Loading secrets…"
        }),
        error_hint("mcp-secret-error", fn() { app.secrets_error.get() }),
      ])
    }),
    form_textarea(
      "mcp-tools",
      "Tools JSON (optional): [{\"name\": \"search\", \"description\": \"...\"}] — leave blank to store the server with no tools",
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_tools.val
      },
      saving,
      "MCP tools JSON (optional)",
      fn(value) { app.mcp_tools.val = value },
    ),
    form_textarea(
      "mcp-artifact",
      "Artifact JSON (optional): {\"name\": \"hello_tool\", \"version\": \"1.0.0\", ...} — appears in the read-only Tools view; blank clears on edit",
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_artifact.val
      },
      saving,
      "MCP artifact JSON (optional)",
      fn(value) { app.mcp_artifact.val = value },
    ),
    form_field(
      "mcp-sessions",
      "text",
      fn() {
        "Sessions allowlist (optional): comma-separated session ids; blank = all sessions"
      },
      fn() {
        let _ = app.mcp_editing.get()
        app.mcp_sessions_text.val
      },
      saving,
      "MCP sessions allowlist (optional)",
      fn(value) { app.mcp_sessions_text.val = value },
    ),
    form_checkbox_row(
      "mcp-enabled",
      fn() { app.mcp_enabled.get() },
      saving,
      "Enabled",
      "Enabled",
      fn(value) { app.mcp_enabled.set(value) },
    ),
    form_actions([
      action_button(
        "mcp-save",
        create_button_class(),
        fn() {
          if saving() {
            "Saving…"
          } else if is_edit() {
            "Save changes"
          } else {
            "Add MCP server"
          }
        },
        busy,
        fn() { app.save_mcp() },
      ),
      action_button(
        "mcp-cancel",
        cancel_button_class(),
        fn() { "Cancel" },
        saving,
        fn() { app.close_mcp_form() },
      ),
    ]),
    form_hint("mcp-key-hint", key_hint),
    form_hint("mcp-tools-hint", fn() {
      "Adding a server stores it without any network probe. Save it, then use Discover tools on its card to fetch the live tools/list and save the result; a re-edit replaces the stored list. Blank allowlist allows every session."
    }),
    form_hint("mcp-artifact-hint", fn() {
      "Artifact metadata is optional and follows the tool-artifact schema (name, version, description, runtime, sourceSha256, wasmSha256, optional visibility/inputSchema/permissions). It only feeds the read-only Tools view; the artifact must be served separately. A blank box clears an existing artifact on edit."
    }),
    form_hint("mcp-credential-hint", fn() {
      "A non-blank auth header needs a token to lease; leave the header blank for a public server, or add the token before discovery or a session call."
    }),
  ]
  form_shell("mcp-form", children)
}

///|
/// The right pane's MCP view: header (count, Add server, Refresh, Close), hint,
/// loading/empty/error/list states and the add/edit form, each a stable reactive region.
fn mcp_view(app : App) -> DomNode {
  let list = fn() { app.mcp_servers.get() }
  let loading = fn() { app.mcp_loading.get() }
  let loaded = fn() { app.mcp_loaded.get() }
  let error = fn() { app.mcp_error.get() }
  let acting = fn() { app.mcp_acting.get() }
  let form_open = fn() { app.mcp_form_open.get() }
  let busy = fn() { acting() != "" || loading() }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    show(fn() { !form_open() }, fn() {
      action_button(
        "mcp-add",
        create_button_class(),
        fn() { "Add MCP server" },
        busy,
        fn() { app.open_mcp_add() },
      )
    }),
    action_button(
      "mcp-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() != "" },
      fn() { app.load_mcp() },
    ),
    action_button(
      "mcp-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_mcp.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "MCP servers",
      "mcp-count",
      fn() { list().length().to_string() },
      actions,
    ),
    p(id="mcp-hint", class=registry_hint_class()) <| [
      text(
        "MCP servers are the external tool servers sessions may call. Adding one stores its URL, auth header, optional tool list and optional session allowlist without a network probe; tokens are write-only and never shown again.",
      ),
    ],
    error_hint("mcp-error", error),
    state_hint(
      "mcp-loading",
      fn() { error() == "" && (!loaded() || (loading() && !has_rows())) },
      fn() { "Loading MCP servers…" },
    ),
    state_hint("mcp-empty", fn() { error() == "" && loaded() && !has_rows() }, fn() {
      "No MCP servers yet. Add one below (with or without a tool list) to make its tools available to sessions."
    }),
    registry_list(
      "mcp-servers",
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(server, index) { mcp_card(app, index, server) },
    ),
    show(form_open, fn() { mcp_form(app) }),
  ]
  pane_frame("mcp-view", registry_view_class("mcp-view"), children)
}

// ---------------------------------------------------------------------------------------
// Skills view
// ---------------------------------------------------------------------------------------

///|
/// One skill card: name, disabled badge (when applicable), description/excerpt, source fact
/// (`git <url> [@ ref]`), short commit with the full 40-hex commit in the title, and Delete.
fn skill_card(app : App, index : Int32, skill : SkillInfo) -> DomNode {
  let busy = fn() { app.skills_acting.get() != "" || app.skills_loading.get() }
  let deleting = fn() { app.skills_acting.get() == "delete:" + skill.name }
  let toggling = fn() { app.skills_acting.get() == "toggle:" + skill.name }
  let head : Array[DomNode] = []
  if !skill.enabled {
    head.push(
      span(
        class=registry_badge_class("muted"),
        dyn_attrs=[
          (
            "title",
            attr_static(
              "Disabled skills stay stored but are not mounted into sessions",
            ),
          ),
        ],
      ) <| [
        text("disabled"),
      ],
    )
  }
  let toggle_label = fn() {
    if toggling() {
      if skill.enabled {
        "Disabling…"
      } else {
        "Enabling…"
      }
    } else if skill.enabled {
      "Disable"
    } else {
      "Enable"
    }
  }
  let children : Array[DomNode] = [
    card_head(skill.name, head),
    p(
      id="skill-description-" + index.to_string(),
      class=registry_description_class(),
    ) <| [
      text(skill_description_text(skill.description)),
    ],
    div(class=registry_facts_class()) <| [
      span(id="skill-source-" + index.to_string(), class=registry_fact_class()) <| [
        text(skill_source_text(skill)),
      ],
      span(
        id="skill-commit-" + index.to_string(),
        class=registry_fact_class(),
        dyn_attrs=[("title", attr_static(skill.commit))],
      ) <| [
        text(skill_commit_text(skill.commit)),
      ],
    ],
    div(class=registry_actions_class()) <| [
      action_button(
        "skill-update-" + index.to_string(),
        cancel_button_class(),
        fn() { "Update" },
        busy,
        fn() { app.begin_skill_update(skill) },
        title=fn() {
          "Prefill the import form to re-import this skill; the existing bytes and record are replaced"
        },
      ),
      action_button(
        "skill-toggle-" + index.to_string(),
        cancel_button_class(),
        toggle_label,
        busy,
        fn() { app.toggle_skill(skill.name, !skill.enabled) },
        title=fn() {
          if skill.enabled {
            "Disabled skills stay stored but are not mounted into sessions; you can enable them again"
          } else {
            "Enable this skill so sessions mount it read-only at /skills"
          }
        },
      ),
      action_button(
        "skill-delete-" + index.to_string(),
        delete_button_class(),
        fn() { action_label(deleting(), "Delete", "Deleting…") },
        busy,
        fn() { app.delete_skill(skill.name) },
        title=fn() {
          "Delete this skill record and its directory under <home>/skills/"
        },
      ),
    ],
  ]
  list_card(
    "skill-" + index.to_string(),
    registry_card_class(false),
    skill.name,
    [("data-enabled", if skill.enabled { "true" } else { "false" })],
    children,
  )
}

///|
/// The Git import form: repository URL (required), optional ref and optional skill name. It
/// stays visible beside the list; while an import runs the button reads "Importing…" and the
/// view says cloning may take a few seconds. The value getters read the acting signal + the
/// Refs, so a successful import clears the fields in place.
fn skill_import_form(app : App) -> DomNode {
  let importing = fn() { app.skills_acting.get() == "import" }
  let busy = fn() { app.skills_acting.get() != "" || app.skills_loading.get() }
  let editing = fn() { app.skill_editing.get() != "" }
  let editing_name = fn() { app.skill_editing.get() }
  form_shell("skill-import-form", [
    form_title("", fn() {
      if editing() {
        "Update skill from Git"
      } else {
        "Import skills from Git"
      }
    }),
    form_field(
      "skill-url",
      "text",
      fn() { "https://host/owner/skills-repo.git" },
      fn() {
        let _ = app.skills_acting.get()
        let _ = app.skill_editing.get()
        app.skill_url.val
      },
      importing,
      "Skills repository URL",
      fn(value) { app.skill_url.val = value },
    ),
    form_field(
      "skill-ref",
      "text",
      fn() { "Branch, tag, or commit (optional)" },
      fn() {
        let _ = app.skills_acting.get()
        let _ = app.skill_editing.get()
        app.skill_ref.val
      },
      importing,
      "Skills repository ref (optional)",
      fn(value) { app.skill_ref.val = value },
    ),
    form_field(
      "skill-name",
      "text",
      fn() {
        if editing() {
          "Skill name to update"
        } else {
          "Only import this skill name (optional)"
        }
      },
      fn() {
        let _ = app.skills_acting.get()
        let _ = app.skill_editing.get()
        app.skill_name.val
      },
      importing,
      "Skill name filter (optional)",
      fn(value) { app.skill_name.val = value },
    ),
    form_actions([
      action_button(
        "skill-import",
        create_button_class(),
        fn() {
          if importing() {
            if editing() {
              "Updating…"
            } else {
              "Importing…"
            }
          } else if editing() {
            "Update skill"
          } else {
            "Import skills"
          }
        },
        busy,
        fn() { app.import_skills() },
      ),
      show(editing, fn() {
        action_button(
          "skill-cancel",
          cancel_button_class(),
          fn() { "Cancel" },
          importing,
          fn() { app.cancel_skill_update() },
        )
      }),
    ]),
    show(editing, fn() {
      p(id="skill-edit-hint", class=registry_hint_class()) <| [
        text(
          "Updating \"" +
          editing_name() +
          "\" re-clones the repository and replaces the existing skill bytes and record; a disabled skill is re-enabled by the re-import.",
        ),
      ]
    }),
    form_hint("", fn() {
      if editing() {
        "The console clones the repository, validates each skill directory and replaces the matching skill under its skill store. Skills are mounted read-only at /skills in every session; disabled skills stay stored but are not mounted."
      } else {
        "The console clones the repository, validates each skill directory (SKILL.md with a name and description) and copies it under its skill store. Skills are mounted read-only at /skills in every session; the model sees only the derived index and nothing is selected automatically."
      }
    }),
  ])
}

///|
/// The right pane's Skills view: header (count, Refresh, Close), the Freehand hint, the Git
/// import form, importing/loading/empty/error/list states and the skill cards. Each state is a
/// separate reactive region so a refresh updates the list in place.
fn skills_view(app : App) -> DomNode {
  let list = fn() { app.skills.get() }
  let loading = fn() { app.skills_loading.get() }
  let loaded = fn() { app.skills_loaded.get() }
  let error = fn() { app.skills_error.get() }
  let acting = fn() { app.skills_acting.get() }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    action_button(
      "skills-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() != "" },
      fn() { app.load_skills() },
    ),
    action_button(
      "skills-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_skills.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "Skills",
      "skills-count",
      fn() { list().length().to_string() },
      actions,
    ),
    p(id="skills-hint", class=registry_hint_class()) <| [
      text(
        "Skills are imported from Git by you, stored by the console and mounted read-only at /skills in every session. The host indexes them per run; the prompt only points at that index, so the model reads a skill only when it decides it needs one.",
      ),
    ],
    skill_import_form(app),
    state_hint("skills-importing", fn() { acting() == "import" }, fn() {
      if app.skill_editing.get() != "" {
        "Cloning and updating the skill from Git… this can take a few seconds."
      } else {
        "Cloning and importing skills from Git… this can take a few seconds."
      }
    }),
    error_hint("skills-error", error),
    state_hint(
      "skills-loading",
      fn() { error() == "" && (!loaded() || (loading() && !has_rows())) },
      fn() { "Loading skills…" },
    ),
    state_hint(
      "skills-empty",
      fn() { error() == "" && loaded() && !has_rows() },
      fn() {
        "No skills imported yet. Import them from a Git repository above; skills stay read-only to sessions."
      },
    ),
    registry_list(
      "skills",
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(skill, index) { skill_card(app, index, skill) },
    ),
  ]
  pane_frame("skills-view", registry_view_class("skills-view"), children)
}

// ---------------------------------------------------------------------------------------
// Toolhost view
// ---------------------------------------------------------------------------------------

///|
/// The right pane's Toolhost view: the console-managed toolhost's facts (mode, URL, image,
/// status, detail) and Start / Stop / Restart. Start and Stop disable when the state makes
/// them meaningless; an external toolhost (`LIMES_TOOLHOST_URL`) disables all three because
/// the console does not manage it. The detail sentence is always shown as text. Every read of
/// the status signal happens inside a text/attribute/show callback.
fn toolhost_view(app : App) -> DomNode {
  let info = fn() { app.toolhost.get() }
  let loading = fn() { app.toolhost_loading.get() }
  let loaded = fn() { app.toolhost_loaded.get() }
  let error = fn() { app.toolhost_error.get() }
  let acting = fn() { app.toolhost_acting.get() }
  let busy = fn() { acting() != "" || loading() }
  let status = fn() {
    match info() {
      Some(value) => value.status
      None => ""
    }
  }
  let tone = fn() {
    match info() {
      Some(value) => toolhost_status_tone(value.status)
      None => ""
    }
  }
  let mode = fn() {
    match info() {
      Some(value) => value.mode
      None => ""
    }
  }
  let url = fn() {
    match info() {
      Some(value) => value.url
      None => ""
    }
  }
  let image = fn() {
    match info() {
      Some(value) => value.image
      None => ""
    }
  }
  let detail = fn() {
    match info() {
      Some(value) => value.detail
      None => ""
    }
  }
  let actions : Array[DomNode] = [
    action_button(
      "toolhost-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() != "" },
      fn() { app.load_toolhost() },
    ),
    action_button(
      "toolhost-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_toolhost.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header("Toolhost", "", fn() { "" }, actions),
    p(id="toolhost-hint", class=registry_hint_class()) <| [
      text(
        "The console manages the local toolhost container that serves active tool artifacts (model-proposed tools and DB tools) at /mcp/<name>. Active tools are served only while it runs. LIMES_TOOLHOST_URL points at an external toolhost the console does not start or stop.",
      ),
    ],
    error_hint("toolhost-error", error),
    show(fn() { info() is Some(_) }, fn() {
      div(class=registry_facts_class()) <| [
        span(
          id="toolhost-status",
          dyn_class=fn() { registry_badge_class(tone()) },
          dyn_attrs=[("data-status", attr_dynamic(status))],
        ) <| [
          text_dyn(fn() { toolhost_status_text(status()) }),
        ],
        span(id="toolhost-mode", class=registry_fact_class()) <| [
          text_dyn(fn() { "mode: " + toolhost_mode_text(mode()) }),
        ],
        span(id="toolhost-url", class=registry_fact_class()) <| [
          text_dyn(fn() { toolhost_url_text(url()) }),
        ],
        span(id="toolhost-image", class=registry_fact_class()) <| [
          text_dyn(fn() { toolhost_image_text(image()) }),
        ],
      ]
    }),
    show(fn() { detail() != "" }, fn() {
      p(id="toolhost-detail", class=registry_detail_class()) <| [
        text_dyn(detail),
      ]
    }),
    state_hint("toolhost-loading", fn() { info() is None && error() == "" }, fn() {
      "Loading toolhost status…"
    }),
    state_hint(
      "toolhost-empty",
      fn() { info() is None && error() == "" && loaded() },
      fn() { "No toolhost status was reported." },
    ),
    div(id="toolhost-actions", class=registry_actions_spaced_class()) <| [
      action_button(
        "toolhost-start",
        create_button_class(),
        fn() { action_label(acting() == "start", "Start", "Starting…") },
        fn() { !toolhost_can_start(info(), busy()) },
        fn() { app.toolhost_action("start") },
        title=fn() { toolhost_start_title(info(), busy()) },
      ),
      action_button(
        "toolhost-stop",
        delete_button_class(),
        fn() { action_label(acting() == "stop", "Stop", "Stopping…") },
        fn() { !toolhost_can_stop(info(), busy()) },
        fn() { app.toolhost_action("stop") },
        title=fn() { toolhost_stop_title(info(), busy()) },
      ),
      action_button(
        "toolhost-restart",
        download_button_class(),
        fn() { action_label(acting() == "restart", "Restart", "Restarting…") },
        fn() { !toolhost_can_restart(info(), busy()) },
        fn() { app.toolhost_action("restart") },
        title=fn() { toolhost_restart_title(info(), busy()) },
      ),
    ],
  ]
  pane_frame("toolhost-view", registry_view_class("toolhost-view"), children)
}

// ---------------------------------------------------------------------------------------
// Secrets view (write-only metadata) and the shared stored-secret selectors
// ---------------------------------------------------------------------------------------

///|
/// `POST /api/secrets` body: `{kind, label, value}`. The value is write-only: the request
/// carries it once and the page never reads or renders it again.
fn secret_create_body(kind : String, label : String, value : String) -> String {
  let entries : Array[(String, Json)] = [
    ("kind", Json::string(kind)),
    ("label", Json::string(label)),
    ("value", Json::string(value)),
  ]
  Json::object(Map::Map(entries)).stringify()
}

///|
/// The secret card's label fact.
fn secret_label_text(label : String) -> String {
  if label == "" {
    "label: —"
  } else {
    "label: " + label
  }
}

///|
/// The secret card's timestamps: only the values the API sent, so an older console that omits
/// them does not invent a date.
fn secret_times_text(created_at : String, updated_at : String) -> String {
  let parts : Array[String] = []
  if created_at != "" {
    parts.push("created " + created_at)
  }
  if updated_at != "" {
    parts.push("updated " + updated_at)
  }
  parts.join(" · ")
}

///|
/// Forget the secrets list, view state and the write-only create form (disconnect / 401).
fn App::reset_secrets_state(self : App) -> Unit {
  self.show_secrets.set(false)
  self.secrets.set([])
  self.secrets_loaded.set(false)
  self.secrets_loading.set(false)
  self.secrets_error.set("")
  self.secrets_acting.set("")
  self.secret_kind.val = ""
  self.secret_label.val = ""
  self.secret_value.val = ""
}

///|
/// Open the Secrets view and load `GET /api/secrets`.
fn App::open_secrets(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_secrets.set(true)
  self.secrets_error.set("")
  self.secret_kind.val = ""
  self.secret_label.val = ""
  self.secret_value.val = ""
  self.load_secrets()
}

///|
/// The sidebar's Secrets button.
fn App::toggle_secrets(self : App) -> Unit {
  if self.show_secrets.get() {
    self.show_secrets.set(false)
    return
  }
  self.open_secrets()
}

///|
/// `GET /api/secrets` — the metadata list (never values). Shared by the Secrets view and the
/// provider/MCP "use an existing secret" selectors; a 401 returns to the token form and any
/// other failure is shown in the caller's error line (Refresh retries).
fn App::load_secrets(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.secrets_loading.get() {
    return
  }
  self.secrets_loading.set(true)
  self.secrets_error.set("")
  request(
    "GET",
    "/api/secrets",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.secrets_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.secrets.set(parse_secrets(reply))
        self.secrets_loaded.set(true)
        self.secrets_error.set("")
        return
      }
      self.secrets_error.set(registry_error_text("load secrets", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.secrets_loading.set(false)
      self.secrets_error.set(registry_network_text("load secrets", message))
    },
  )
}

///|
/// `POST /api/secrets {kind, label, value}` — store a write-only secret. Success clears the
/// form (including the value draft), announces the created id and reloads the metadata list;
/// a refusal keeps the typed fields and shows the console sentence. The value is never
/// rendered back.
fn App::create_secret(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.secrets_acting.get() != "" {
    return
  }
  let kind = self.secret_kind.val.trim().to_owned()
  let label = self.secret_label.val.trim().to_owned()
  let value = self.secret_value.val
  if kind == "" {
    self.say("Secret kind is required.")
    return
  }
  if value.trim() == "" {
    self.say("Secret value is required.")
    return
  }
  self.secrets_acting.set("save")
  self.clear_notice()
  request(
    "POST",
    "/api/secrets",
    token,
    Some(secret_create_body(kind, label, value)),
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      if status == 401 {
        self.secrets_acting.set("")
        self.reject_token()
        return
      }
      if status == 201 || status == 200 {
        let id = parse_created_secret_id(reply)
        // Clear the drafts (including the value) before the acting signal the getters read.
        self.secret_kind.val = ""
        self.secret_label.val = ""
        self.secret_value.val = ""
        self.secrets_acting.set("")
        self.say(
          if id == "" {
            "secret created"
          } else {
            "secret \"" + id + "\" created"
          },
          ok=true,
        )
        self.load_secrets()
        return
      }
      self.secrets_acting.set("")
      self.say(registry_error_text("create the secret", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.secrets_acting.set("")
      self.say(registry_network_text("create the secret", message))
    },
  )
}

///|
/// `DELETE /api/secrets/{id}` — remove an unreferenced secret and reload the list. A `409`
/// (still referenced by a provider/MCP server) shows the console's sentence and keeps the
/// card, so the person sees exactly what references it.
fn App::delete_secret(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || self.secrets_acting.get() != "" {
    return
  }
  self.secrets_acting.set("delete:" + id)
  self.clear_notice()
  request(
    "DELETE",
    "/api/secrets/" + encode_component(id),
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.secrets_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 204 || status == 200 {
        self.say("secret \"" + id + "\" deleted", ok=true)
        self.load_secrets()
        return
      }
      self.say(
        registry_error_text("delete secret \"" + id + "\"", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.secrets_acting.set("")
      self.say(registry_network_text("delete secret \"" + id + "\"", message))
    },
  )
}

///|
/// One secret card: id, kind, label, full fingerprint, timestamps (metadata only — no value)
/// and Delete. A delete refusal (notably 409 while referenced) keeps the card.
fn secret_card(app : App, index : Int32, secret : SecretInfo) -> DomNode {
  let busy = fn() {
    app.secrets_acting.get() != "" || app.secrets_loading.get()
  }
  let deleting = fn() { app.secrets_acting.get() == "delete:" + secret.id }
  let children : Array[DomNode] = [
    card_head(secret.id, [
      span(class=registry_badge_class("muted")) <| [
        text(if secret.kind == "" { "secret" } else { secret.kind }),
      ],
    ]),
    div(class=registry_facts_class()) <| [
      span(id="secret-id-" + index.to_string(), class=registry_fact_class()) <| [
        text("id: " + secret.id),
      ],
      span(id="secret-kind-" + index.to_string(), class=registry_fact_class()) <| [
        text("kind: " + (if secret.kind == "" { "—" } else { secret.kind })),
      ],
      span(id="secret-label-" + index.to_string(), class=registry_fact_class()) <| [
        text(secret_label_text(secret.label)),
      ],
      span(
        id="secret-fingerprint-" + index.to_string(),
        class=registry_fact_class(),
        dyn_attrs=[("title", attr_static(secret.fingerprint))],
      ) <| [
        text(
          "fingerprint: " +
          (if secret.fingerprint == "" { "—" } else { secret.fingerprint }),
        ),
      ],
      span(id="secret-times-" + index.to_string(), class=registry_fact_class()) <| [
        text(secret_times_text(secret.created_at, secret.updated_at)),
      ],
      span(id="secret-store-" + index.to_string(), class=registry_fact_class()) <| [
        text(secret_store_text(secret.available, secret.problem)),
      ],
    ],
    div(class=registry_actions_class()) <| [
      action_button(
        "secret-delete-" + index.to_string(),
        delete_button_class(),
        fn() { action_label(deleting(), "Delete", "Deleting…") },
        busy,
        fn() { app.delete_secret(secret.id) },
        title=fn() {
          "Delete this secret; a secret still referenced by a provider or MCP server is refused"
        },
      ),
    ],
  ]
  list_card(
    "secret-" + index.to_string(),
    registry_card_class(false),
    secret.id,
    [],
    children,
  )
}

///|
/// The right pane's Secrets view: header (count, Refresh, Close), the write-only hint, the
/// create form and the metadata list with loading/empty/error states. Every value is
/// write-only; nothing here renders a secret value.
fn secrets_view(app : App) -> DomNode {
  let list = fn() { app.secrets.get() }
  let loading = fn() { app.secrets_loading.get() }
  let loaded = fn() { app.secrets_loaded.get() }
  let error = fn() { app.secrets_error.get() }
  let acting = fn() { app.secrets_acting.get() }
  let busy = fn() { acting() != "" || loading() }
  let saving = fn() { acting() == "save" }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    action_button(
      "secrets-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() != "" },
      fn() { app.load_secrets() },
    ),
    action_button(
      "secrets-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_secrets.set(false) },
    ),
  ]
  let form : Array[DomNode] = [
    form_title("secret-form-title", fn() { "Add secret" }),
    form_field(
      "secret-kind",
      "text",
      fn() { "Kind (e.g. git-token, provider-api-key)" },
      fn() {
        let _ = app.secrets_acting.get()
        app.secret_kind.val
      },
      saving,
      "Secret kind",
      fn(value) { app.secret_kind.val = value },
    ),
    form_field(
      "secret-label",
      "text",
      fn() { "Label (optional; shown in the list)" },
      fn() {
        let _ = app.secrets_acting.get()
        app.secret_label.val
      },
      saving,
      "Secret label (optional)",
      fn(value) { app.secret_label.val = value },
    ),
    form_field(
      "secret-value",
      "password",
      fn() { "Secret value (write-only; never shown again)" },
      fn() {
        let _ = app.secrets_acting.get()
        app.secret_value.val
      },
      saving,
      "Secret value (write-only)",
      fn(value) { app.secret_value.val = value },
      autocomplete="off",
    ),
    form_actions([
      action_button(
        "secret-save",
        create_button_class(),
        fn() { action_label(saving(), "Add secret", "Saving…") },
        busy,
        fn() { app.create_secret() },
      ),
    ]),
    form_hint("secret-key-hint", fn() {
      "The value is write-only: the console stores it and only ever returns metadata (id, kind, label, fingerprint, timestamps). Providers and MCP servers can reference a stored secret by id."
    }),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "Secrets",
      "secrets-count",
      fn() { list().length().to_string() },
      actions,
    ),
    p(id="secrets-hint", class=registry_hint_class()) <| [
      text(
        "Secrets are the write-only credential values providers and MCP servers lease. This view manages their metadata; values are never returned or displayed. Deleting a secret still referenced by a provider or MCP server is refused by the console.",
      ),
    ],
    form_shell("secret-form", form),
    error_hint("secrets-error", error),
    state_hint(
      "secrets-loading",
      fn() { error() == "" && (!loaded() || (loading() && !has_rows())) },
      fn() { "Loading secrets…" },
    ),
    state_hint(
      "secrets-empty",
      fn() { error() == "" && loaded() && !has_rows() },
      fn() {
        "No secrets yet. Add one below, or let a provider/MCP form create one from a typed key."
      },
    ),
    registry_list(
      "secrets",
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(secret, index) { secret_card(app, index, secret) },
    ),
  ]
  pane_frame("secrets-view", registry_view_class("secrets-view"), children)
}

// ---------------------------------------------------------------------------------------
// Session provider override (session detail's compact Provider control)
// ---------------------------------------------------------------------------------------

///|
/// The `PUT /api/sessions/{id}/provider` body: `{provider: "<name>"}` or `{provider: null}`.
fn session_provider_body(provider : String?) -> String {
  let value = match provider {
    Some(name) => Json::string(name)
    None => Json::null()
  }
  Json::object(Map::Map([("provider", value)])).stringify()
}

///|
/// The override select's options: "Use default" (`""`) plus every provider name.
fn session_provider_options(names : Array[String]) -> Array[(String, String)] {
  let out : Array[(String, String)] = [("", "Use default")]
  for name in names {
    if name != "" {
      out.push((name, name))
    }
  }
  out
}

///|
/// The current-override fact in the detail control: default or the named provider; while the
/// first read is in flight it says so instead of guessing.
fn session_provider_current_text(loaded : Bool, provider : String) -> String {
  if !loaded {
    "Provider: loading…"
  } else if provider == "" {
    "Provider: default"
  } else {
    "Provider: " + provider
  }
}

///|
/// Reset the selected session's override read/action state (selection change, cleared
/// session, disconnect). The cached provider names are separate and survive selection changes.
fn App::reset_session_provider(self : App) -> Unit {
  self.session_provider.set("")
  self.session_provider_loaded.set(false)
  self.session_provider_loading.set(false)
  self.session_provider_error.set("")
  self.session_provider_draft.set("")
  self.session_provider_acting.set("")
}

///|
/// Forget the cached provider names (disconnect / token rejection).
fn App::reset_session_provider_choices(self : App) -> Unit {
  self.session_provider_choices.set([])
  self.session_provider_choices_loaded.set(false)
  self.session_provider_choices_loading.set(false)
  self.session_provider_choices_error.set("")
}

///|
/// `GET /api/sessions/{id}/provider` — the session's current override (`provider` is a name or
/// null). Loaded when the selection changes, never from a poll; a late answer for a previous
/// selection is dropped.
fn App::load_session_provider(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" || id == "" || self.session_provider_loading.get() {
    return
  }
  self.session_provider_loading.set(true)
  self.session_provider_error.set("")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/provider",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let provider = json_string(parse_json(reply), "provider")
        self.session_provider.set(provider)
        self.session_provider_draft.set(provider)
        self.session_provider_loaded.set(true)
        self.session_provider_error.set("")
        return
      }
      self.session_provider_error.set(
        registry_error_text("load the session provider", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_loading.set(false)
      self.session_provider_error.set(
        registry_network_text("load the session provider", message),
      )
    },
  )
}

///|
/// `GET /api/providers` for the detail select's names. Cached across selections; provider
/// registry changes invalidate the cache, and it is refreshed when the session selection
/// changes or a provider action invalidates it. Empty list on failure is not cached.
fn App::load_session_provider_choices(self : App) -> Unit {
  let token = self.token.get()
  if token == "" ||
    self.session_provider_choices_loading.get() ||
    self.session_provider_choices_loaded.get() {
    return
  }
  self.session_provider_choices_loading.set(true)
  self.session_provider_choices_error.set("")
  request(
    "GET",
    "/api/providers",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.session_provider_choices_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let names : Array[String] = []
        for provider in parse_providers(reply) {
          // Only enabled providers are selectable for an override; a disabled provider is
          // refused by the API and would be dropped by the lease control.
          if provider.name != "" && provider.enabled {
            names.push(provider.name)
          }
        }
        self.session_provider_choices.set(names)
        self.session_provider_choices_loaded.set(true)
        self.session_provider_choices_error.set("")
        return
      }
      self.session_provider_choices_error.set(
        registry_error_text("load providers", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.session_provider_choices_loading.set(false)
      self.session_provider_choices_error.set(
        registry_network_text("load providers", message),
      )
    },
  )
}

///|
/// Save the detail control's selected provider through `PUT /api/sessions/{id}/provider`
/// `{provider: name}`. Success applies the returned override in place; the selected session
/// changing mid-flight drops the answer.
fn App::save_session_provider(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" || self.session_provider_acting.get() != "" {
    return
  }
  let name = self.session_provider_draft.get().trim().to_owned()
  if name == "" {
    self.say(
      "Choose a provider to override, or use Clear to remove the override.",
    )
    return
  }
  self.session_provider_acting.set("save")
  self.clear_notice()
  request(
    "PUT",
    "/api/sessions/" + encode_component(id) + "/provider",
    token,
    Some(session_provider_body(Some(name))),
    fn(status, reply) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let applied = json_string(parse_json(reply), "provider")
        let value = if applied == "" { name } else { applied }
        self.session_provider.set(value)
        self.session_provider_draft.set(value)
        self.session_provider_loaded.set(true)
        self.session_provider_error.set("")
        self.say("session provider set to \"" + value + "\"", ok=true)
        return
      }
      self.say(registry_error_text("set the session provider", status, reply))
    },
    fn(message) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_acting.set("")
      self.say(registry_network_text("set the session provider", message))
    },
  )
}

///|
/// Clear the selected session's override through `PUT /api/sessions/{id}/provider`
/// `{provider: null}` so the session leases the default provider again. Success updates the
/// control in place.
fn App::clear_session_provider(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" || self.session_provider_acting.get() != "" {
    return
  }
  self.session_provider_acting.set("clear")
  self.clear_notice()
  request(
    "PUT",
    "/api/sessions/" + encode_component(id) + "/provider",
    token,
    Some(session_provider_body(None)),
    fn(status, reply) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.session_provider.set("")
        self.session_provider_draft.set("")
        self.session_provider_loaded.set(true)
        self.session_provider_error.set("")
        self.say(
          "session provider cleared (uses the default provider)",
          ok=true,
        )
        return
      }
      self.say(registry_error_text("clear the session provider", status, reply))
    },
    fn(message) {
      if self.token.get() != token || self.selected.get() != id {
        return
      }
      self.session_provider_acting.set("")
      self.say(registry_network_text("clear the session provider", message))
    },
  )
}

///|
/// The compact Provider control near the detail meta: current override fact, a select
/// ("Use default" + providers), Save and Clear, with loading/error/acting states. Every
/// dynamic read is inside a text/show/disabled callback so facts polls patch it in place.
fn session_provider_control(app : App) -> DomNode {
  let loaded = fn() { app.session_provider_loaded.get() }
  let loading = fn() { app.session_provider_loading.get() }
  let error = fn() { app.session_provider_error.get() }
  let current = fn() { app.session_provider.get() }
  let draft = fn() { app.session_provider_draft.get() }
  let acting = fn() { app.session_provider_acting.get() }
  let choices = fn() { app.session_provider_choices.get() }
  let choices_loading = fn() { app.session_provider_choices_loading.get() }
  let choices_loaded = fn() { app.session_provider_choices_loaded.get() }
  let choices_error = fn() { app.session_provider_choices_error.get() }
  let busy = fn() { acting() != "" || loading() || !loaded() }
  let saving = fn() { acting() == "save" }
  let clearing = fn() { acting() == "clear" }
  div(id="session-provider-control", class=registry_facts_class()) <| [
    span(id="session-provider-current", class=registry_fact_class()) <| [
      reactive_text(fn() { session_provider_current_text(loaded(), current()) }),
    ],
    form_select_labeled_row(
      "session-provider",
      "Provider",
      fn() { session_provider_options(choices()) },
      draft,
      busy,
      fn(value) { app.session_provider_draft.set(value) },
    ),
    action_button(
      "session-provider-save",
      download_button_class(),
      fn() { action_label(saving(), "Save", "Saving…") },
      fn() { busy() || draft().trim() == "" },
      fn() { app.save_session_provider() },
      title=fn() {
        if draft().trim() == "" {
          "Choose a provider (or select Use default and Clear)"
        } else {
          "Override this session's provider with \"" + draft() + "\""
        }
      },
    ),
    action_button(
      "session-provider-clear",
      cancel_button_class(),
      fn() { action_label(clearing(), "Clear", "Clearing…") },
      busy,
      fn() { app.clear_session_provider() },
      title=fn() {
        "Remove the session's provider override and use the default provider"
      },
    ),
    show(fn() { loading() && !loaded() }, fn() {
      p(id="session-provider-loading", class=view_hint_class()) <| [
        text("Loading session provider…"),
      ]
    }),
    show(fn() { error() != "" }, fn() {
      p(id="session-provider-error", class=notice_class(false)) <| [
        reactive_text(error),
      ]
    }),
    show(fn() { choices_loading() && !choices_loaded() }, fn() {
      p(id="session-provider-choices-loading", class=view_hint_class()) <| [
        text("Loading providers…"),
      ]
    }),
    show(fn() { choices_error() != "" }, fn() {
      p(id="session-provider-choices-error", class=notice_class(false)) <| [
        reactive_text(choices_error),
      ]
    }),
    show(fn() { loaded() && choices_loaded() && choices().length() == 0 }, fn() {
      p(id="session-provider-none", class=view_hint_class()) <| [
        text("No providers configured — add one in the Providers view."),
      ]
    }),
    show(fn() { error() != "" || choices_error() != "" }, fn() {
      action_button(
        "session-provider-retry",
        download_button_class(),
        fn() { "Retry" },
        fn() { loading() || choices_loading() },
        fn() {
          if app.selected.get() != "" {
            app.session_provider_choices_loaded.set(false)
            app.load_session_provider(app.selected.get())
            app.load_session_provider_choices()
          }
        },
        title=fn() { "Retry loading the session provider and provider list" },
      )
    }),
  ]
}
