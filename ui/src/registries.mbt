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
  has_credential : Bool
  is_default : Bool
  enabled : Bool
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
  tools : Array[Json]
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
    out.push({
      name,
      base_url: json_string(row, "base_url"),
      style: json_string(row, "style"),
      has_credential: json_bool(row, "has_credential"),
      is_default: json_bool(row, "is_default") ||
      (name != "" && name == default_name),
      enabled: json_bool_or(row, "enabled", true),
    })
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
/// `GET /api/mcp-servers` — `{servers: [...]}` (a bare array is tolerated).
fn parse_mcp_servers(body : String) -> Array[McpServerInfo] {
  let out : Array[McpServerInfo] = []
  let data = parse_json(body)
  for row in list_rows(data, "servers") {
    out.push({
      name: json_string(row, "name"),
      url: json_string(row, "url"),
      auth_header: json_string(row, "auth_header"),
      has_credential: json_bool(row, "has_credential"),
      tools: parse_mcp_tools(row),
      enabled: json_bool_or(row, "enabled", true),
      sessions: parse_mcp_sessions(row),
    })
  }
  out
}

///|
/// `GET /api/skills` — `{skills: [...]}` (a bare array is tolerated).
fn parse_skills(body : String) -> Array[SkillInfo] {
  let out : Array[SkillInfo] = []
  let data = parse_json(body)
  for row in list_rows(data, "skills") {
    out.push({
      name: json_string(row, "name"),
      description: json_string(row, "description"),
      source: json_string(row, "source"),
      source_url: json_string(row, "source_url"),
      source_ref: json_string(row, "source_ref"),
      commit: json_string(row, "commit"),
      enabled: json_bool_or(row, "enabled", true),
    })
  }
  out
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
fn provider_credential_text(has_credential : Bool) -> String {
  if has_credential {
    "API key: set"
  } else {
    "API key: not set"
  }
}

///|
/// The MCP credential fact.
fn mcp_credential_text(has_credential : Bool) -> String {
  if has_credential {
    "credential: set"
  } else {
    "credential: not set"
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
/// `POST /api/providers` body: `{name, base_url, style, credential?, make_default?}`. The
/// credential is included only when the person typed a value (write-only); `make_default` only
/// when ticked.
fn provider_create_body(
  name : String,
  base_url : String,
  style : String,
  api_key : String,
  make_default : Bool,
) -> String {
  let entries : Array[(String, Json)] = [
    ("name", Json::string(name)),
    ("base_url", Json::string(base_url)),
    ("style", Json::string(style)),
  ]
  if api_key != "" {
    entries.push(("credential", credential_json("API key", api_key)))
  }
  if make_default {
    entries.push(("make_default", Json::boolean(true)))
  }
  Json::object(Map::Map(entries)).stringify()
}

///|
/// `PUT /api/providers/{name}` body: `{base_url, style, credential?}`. A blank key field omits
/// `credential`, which the console reads as "keep the stored key"; a non-blank value rotates it.
fn provider_update_body(
  base_url : String,
  style : String,
  api_key : String,
) -> String {
  let entries : Array[(String, Json)] = [
    ("base_url", Json::string(base_url)),
    ("style", Json::string(style)),
  ]
  if api_key != "" {
    entries.push(("credential", credential_json("API key", api_key)))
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
/// The shared MCP body builder: `{url, auth_header, tools, sessions, enabled, credential?}`.
/// Create adds `name`; update omits it and targets `/api/mcp-servers/{name}`.
fn mcp_body(
  name : String?,
  url : String,
  auth_header : String,
  api_key : String,
  tools : Json,
  sessions : Array[String],
  enabled : Bool,
) -> String {
  let entries : Array[(String, Json)] = []
  match name {
    Some(value) => entries.push(("name", Json::string(value)))
    None => ()
  }
  entries.push(("url", Json::string(url)))
  entries.push(("auth_header", Json::string(auth_header)))
  entries.push(("tools", tools))
  entries.push(("sessions", mcp_sessions_json(sessions)))
  entries.push(("enabled", Json::boolean(enabled)))
  if api_key != "" {
    entries.push(("credential", credential_json("Token / credential", api_key)))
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
) -> String {
  mcp_body(Some(name), url, auth_header, api_key, tools, sessions, enabled)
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
) -> String {
  mcp_body(None, url, auth_header, api_key, tools, sessions, enabled)
}

///|
/// `POST /api/skills/import` body: `{url, ref?, name?}` — blank optional fields are omitted so
/// the console applies its own default (repository default branch / every skill in the repo).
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
fn imported_skills_text(names : Array[String]) -> String {
  if names.length() == 0 {
    "no skills were imported"
  } else if names.length() == 1 {
    "imported 1 skill: " + names[0]
  } else {
    "imported " + names.length().to_string() + " skills: " + names.join(", ")
  }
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
  self.mcp_sessions_text.val = ""
  self.mcp_enabled.set(true)
  self.skills.set([])
  self.skills_loaded.set(false)
  self.skills_loading.set(false)
  self.skills_error.set("")
  self.skills_acting.set("")
  self.skill_url.val = ""
  self.skill_ref.val = ""
  self.skill_name.val = ""
  self.toolhost.set(None)
  self.toolhost_loaded.set(false)
  self.toolhost_loading.set(false)
  self.toolhost_error.set("")
  self.toolhost_acting.set("")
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
  self.provider_form_open.set(true)
  self.focus_after.val = "provider-name"
}

///|
/// Open the edit form for a provider, prefilled with its name/base URL/style. The API key
/// field is always blank: the stored value is write-only and never read back.
fn App::open_provider_edit(self : App, name : String) -> Unit {
  for provider in self.providers.get() {
    if provider.name == name {
      self.provider_editing.set(name)
      self.provider_name.val = provider.name
      self.provider_base.val = provider.base_url
      self.provider_style.val = provider_style_value(provider.style)
      self.provider_key.val = ""
      self.provider_make_default.set(false)
      self.provider_form_open.set(true)
      self.focus_after.val = "provider-base-url"
      return
    }
  }
}

///|
/// Close the provider form, discard its drafts and return focus to the Add button.
fn App::close_provider_form(self : App) -> Unit {
  self.clear_provider_form()
  self.focus_after.val = "provider-add"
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
    provider_update_body(base_url, style, key)
  } else {
    provider_create_body(
      name,
      base_url,
      style,
      key,
      self.provider_make_default.get(),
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
        self.focus_after.val = "provider-add"
        self.say(
          "provider \"" +
          label +
          "\" " +
          (if is_edit { "updated" } else { "added" }),
          ok=true,
        )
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
  self.mcp_sessions_text.val = ""
  self.mcp_enabled.set(true)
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
  self.mcp_form_open.set(true)
  self.focus_after.val = "mcp-name"
}

///|
/// Open the edit form for an MCP server, prefilled with its URL, auth header, stored tools
/// JSON, allowlist and enabled flag. The token/credential field stays blank (write-only).
fn App::open_mcp_edit(self : App, name : String) -> Unit {
  for server in self.mcp_servers.get() {
    if server.name == name {
      self.mcp_editing.set(name)
      self.mcp_name.val = server.name
      self.mcp_url.val = server.url
      self.mcp_auth_header.val = server.auth_header
      self.mcp_key.val = ""
      self.mcp_tools.val = mcp_tools_text_value(server.tools)
      self.mcp_sessions_text.val = mcp_sessions_text_value(server.sessions)
      self.mcp_enabled.set(server.enabled)
      self.mcp_form_open.set(true)
      self.focus_after.val = "mcp-url"
      return
    }
  }
}

///|
/// Close the MCP form and discard its drafts.
fn App::close_mcp_form(self : App) -> Unit {
  self.clear_mcp_form()
  self.focus_after.val = "mcp-add"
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
  let sessions = parse_sessions_text(self.mcp_sessions_text.val)
  let enabled = self.mcp_enabled.get()
  let method_ = if is_edit { "PUT" } else { "POST" }
  let path = if is_edit {
    "/api/mcp-servers/" + encode_component(editing)
  } else {
    "/api/mcp-servers"
  }
  let payload = if is_edit {
    mcp_update_body(url, auth_header, key, tools, sessions, enabled)
  } else {
    mcp_create_body(name, url, auth_header, key, tools, sessions, enabled)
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
        self.focus_after.val = "mcp-add"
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
      self.skills_acting.set("")
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 201 || status == 200 {
        let imported = parse_imported_names(reply)
        self.skill_url.val = ""
        self.skill_ref.val = ""
        self.skill_name.val = ""
        self.say(imported_skills_text(imported), ok=true)
        self.load_skills()
        return
      }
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
fn App::load_toolhost(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.toolhost_loading.get() {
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
        return
      }
      self.toolhost_error.set(
        registry_error_text("load toolhost status", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.toolhost_loading.set(false)
      self.toolhost_error.set(
        registry_network_text("load toolhost status", message),
      )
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
/// (plus an unknown stored style so editing never rewrites it). The change handler sits on the
/// row wrapper because change events bubble; a repaint rebuilds the selection from the draft.
fn provider_style_row(app : App, disabled : Bool) -> DomNode {
  let current = app.provider_style.val
  let options : Array[DomNode] = []
  for style in provider_style_options(current) {
    let attrs = [("value", attr_static(style))]
    if style == current {
      attrs.push(("selected", attr_static("selected")))
    }
    options.push(jsx("option", attrs, [text(style)]))
  }
  let attrs = [
    ("id", attr_static("provider-style")),
    ("className", attr_static(registry_field_class())),
    ("aria-label", attr_static("Wire style")),
  ]
  if disabled {
    attrs.push(("disabled", attr_static("true")))
  }
  div(
    class=registry_check_row_class(),
    on=events().change(fn(ev) {
      app.provider_style.val = ev.target().as_any()._get("value").to_string()
    }),
  ) <| [
    label(for_="provider-style", class=registry_check_label_class()) <| [
      text("Wire style"),
    ],
    jsx("select", attrs, options),
  ]
}

///|
/// One provider card: name, default/disabled badges, base URL, style, credential state (never
/// the value) and Edit / Set default / Delete actions. The default provider's Set default
/// button is disabled; all actions disable while a provider request is in flight.
fn provider_card(app : App, index : Int32, provider : ProviderInfo) -> DomNode {
  let acting = app.provider_acting.get()
  let busy = acting != "" || app.providers_loading.get()
  let deleting = acting == "delete:" + provider.name
  let defaulting = acting == "default:" + provider.name
  let children : Array[DomNode] = []
  let head : Array[DomNode] = [
    span(class=registry_name_class()) <| [
      text(provider.name),
    ],
  ]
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
  children.push(div(class=registry_head_class()) <| head)
  children.push(
    span(id="provider-url-" + index.to_string(), class=registry_url_class()) <| [
      text(provider.base_url),
    ],
  )
  children.push(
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
        text(provider_credential_text(provider.has_credential)),
      ],
    ],
  )
  children.push(
    div(class=registry_actions_class()) <| [
      button(
        id="provider-edit-" + index.to_string(),
        class=download_button_class(),
        disabled=busy,
        dyn_attrs=[
          (
            "title",
            attr_static("Edit this provider's base URL, wire style or API key"),
          ),
        ],
        on=events().click(fn(_) { app.open_provider_edit(provider.name) }),
      ) <| [
        text("Edit"),
      ],
      button(
        id="provider-default-action-" + index.to_string(),
        class=download_button_class(),
        disabled=busy || provider.is_default,
        dyn_attrs=[
          (
            "title",
            attr_static(
              if provider.is_default {
                "This provider is already the default"
              } else {
                "Make this provider the default for sessions without an override"
              },
            ),
          ),
        ],
        on=events().click(fn(_) { app.set_default_provider(provider.name) }),
      ) <| [
        text(if defaulting { "Setting…" } else { "Set default" }),
      ],
      button(
        id="provider-delete-" + index.to_string(),
        class=delete_button_class(),
        disabled=busy,
        dyn_attrs=[
          (
            "title",
            attr_static(
              "Delete this provider and its stored credential reference",
            ),
          ),
        ],
        on=events().click(fn(_) { app.delete_provider(provider.name) }),
      ) <| [
        text(if deleting { "Deleting…" } else { "Delete" }),
      ],
    ],
  )
  li(
    id="provider-" + index.to_string(),
    class=registry_card_class(provider.is_default),
    dyn_attrs=[
      ("data-name", attr_static(provider.name)),
      (
        "data-default",
        attr_static(if provider.is_default { "true" } else { "false" }),
      ),
    ],
  ) <| children
}

///|
/// The provider add/edit form. Editing prefills name (disabled), base URL and style; the API
/// key field is always empty and write-only (blank on edit keeps the stored key; a new value
/// rotates it). Adding offers "Make default". Save/Cancel disable while a request is in flight.
fn provider_form(app : App) -> DomNode {
  let editing = app.provider_editing.get()
  let is_edit = editing != ""
  let saving = app.provider_acting.get() == "save"
  let busy = app.provider_acting.get() != "" || app.providers_loading.get()
  let title = if is_edit { "Edit provider" } else { "Add provider" }
  let key_placeholder = if is_edit {
    "Leave blank to keep the current key"
  } else {
    "API key (optional; stored write-only)"
  }
  let key_hint = if is_edit {
    "The stored API key is never shown. Leave the key blank to keep it; enter a new value to replace it."
  } else {
    "The API key is write-only: the console stores it and never returns or displays it."
  }
  let checked = app.provider_make_default.get()
  let save_label = if saving {
    "Saving…"
  } else if is_edit {
    "Save changes"
  } else {
    "Add provider"
  }
  let children : Array[DomNode] = [
    p(id="provider-form-title", class=registry_form_title_class()) <| [
      text(title),
    ],
    input(
      id="provider-name",
      class=registry_field_class(),
      type_="text",
      placeholder="Provider name (e.g. magpie)",
      value=app.provider_name.val,
      disabled=is_edit || saving,
      dyn_attrs=[("aria-label", attr_static("Provider name"))],
      on=events().input(fn(ev) {
        app.provider_name.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="provider-base-url",
      class=registry_field_class(),
      type_="text",
      placeholder="https://api.example.com/v1",
      value=app.provider_base.val,
      disabled=saving,
      dyn_attrs=[("aria-label", attr_static("Provider base URL"))],
      on=events().input(fn(ev) {
        app.provider_base.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    provider_style_row(app, saving),
    input(
      id="provider-api-key",
      class=registry_field_class(),
      type_="password",
      placeholder=key_placeholder,
      value=app.provider_key.val,
      disabled=saving,
      dyn_attrs=[
        ("aria-label", attr_static("API key (write-only)")),
        ("autocomplete", attr_static("off")),
      ],
      on=events().input(fn(ev) {
        app.provider_key.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
  ]
  if !is_edit {
    children.push(
      div(class=registry_check_row_class()) <| [
        input(
          id="provider-make-default",
          class=registry_check_class(),
          type_="checkbox",
          checked~,
          disabled=saving,
          dyn_attrs=[("aria-label", attr_static("Make default"))],
          on=events().change(fn(ev) {
            let value = ev.target().as_any()._get("checked").to_string()
            app.provider_make_default.set(value == "true")
          }),
        ),
        label(for_="provider-make-default", class=registry_check_label_class()) <| [
          text("Make default"),
        ],
      ],
    )
  }
  children.push(
    div(class=registry_form_actions_class()) <| [
      button(
        id="provider-save",
        class=create_button_class(),
        disabled=busy,
        on=events().click(fn(_) { app.save_provider() }),
      ) <| [
        text(save_label),
      ],
      button(
        id="provider-cancel",
        class=cancel_button_class(),
        disabled=saving,
        on=events().click(fn(_) { app.close_provider_form() }),
      ) <| [
        text("Cancel"),
      ],
    ],
  )
  children.push(
    p(id="provider-key-hint", class=registry_form_hint_class()) <| [
      text(key_hint),
    ],
  )
  div(id="provider-form", class=registry_form_class()) <| children
}

///|
/// The right pane's Providers view: header (count, Add provider, Refresh, Close), the
/// write-only hint, loading/empty/error/list states and the add/edit form. The session list,
/// notice and connection banner stay around it.
fn providers_view(app : App) -> DomNode {
  let list = app.providers.get()
  let loading = app.providers_loading.get()
  let loaded = app.providers_loaded.get()
  let error = app.providers_error.get()
  let acting = app.provider_acting.get()
  let form_open = app.provider_form_open.get()
  let busy = acting != "" || loading
  let children : Array[DomNode] = []
  let actions : Array[DomNode] = []
  if !form_open {
    actions.push(
      button(
        id="provider-add",
        class=create_button_class(),
        disabled=busy,
        on=events().click(fn(_) { app.open_provider_add() }),
      ) <| [
        text("Add provider"),
      ],
    )
  }
  actions.push(
    button(
      id="providers-refresh",
      class=cancel_button_class(),
      disabled=loading || acting != "",
      on=events().click(fn(_) { app.load_providers() }),
    ) <| [
      text("Refresh"),
    ],
  )
  actions.push(
    button(
      id="providers-close",
      class=cancel_button_class(),
      on=events().click(fn(_) { app.show_providers.set(false) }),
    ) <| [
      text("Close"),
    ],
  )
  children.push(
    div(class=files_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("Providers"),
      ],
      span(id="providers-count", class=count_class()) <| [
        text(list.length().to_string()),
      ],
      div(class=files_actions_class()) <| actions,
    ],
  )
  children.push(
    p(id="providers-hint", class=registry_hint_class()) <| [
      text(
        "Providers are the model endpoints sessions can use; each session's gateway leases the default provider (or a per-session override). API keys are write-only: the console stores them and never shows them again.",
      ),
    ],
  )
  if error != "" {
    children.push(
      p(id="providers-error", class=registry_notice_class()) <| [
        text(error),
      ],
    )
  } else if loading && list.length() == 0 {
    children.push(
      p(id="providers-loading", class=registry_hint_class()) <| [
        text("Loading providers…"),
      ],
    )
  } else if loaded && list.length() == 0 {
    children.push(
      p(id="providers-empty", class=registry_hint_class()) <| [
        text(
          "No providers yet. Add one below; without a provider, sessions cannot lease a model endpoint.",
        ),
      ],
    )
  } else if loaded {
    let rows : Array[DomNode] = []
    for i, provider in list {
      rows.push(provider_card(app, i, provider))
    }
    children.push(ul(id="providers", class=registry_list_class()) <| rows)
  } else {
    children.push(
      p(id="providers-loading", class=registry_hint_class()) <| [
        text("Loading providers…"),
      ],
    )
  }
  if form_open {
    children.push(provider_form(app))
  }
  section(id="providers-view", class=registry_view_class("providers-view")) <| children
}

// ---------------------------------------------------------------------------------------
// MCP servers view
// ---------------------------------------------------------------------------------------

///|
/// One MCP server card: name, enabled/disabled badge, URL, auth header, credential state (never
/// the value), tool count (with the stored tool names in the title), session allowlist and
/// Edit/Delete actions. An empty tool list is a valid stored server ("no tools").
fn mcp_card(app : App, index : Int32, server : McpServerInfo) -> DomNode {
  let acting = app.mcp_acting.get()
  let busy = acting != "" || app.mcp_loading.get()
  let deleting = acting == "delete:" + server.name
  let children : Array[DomNode] = []
  let head : Array[DomNode] = [
    span(class=registry_name_class()) <| [
      text(server.name),
    ],
  ]
  head.push(
    span(
      id="mcp-enabled-" + index.to_string(),
      class=registry_badge_class(if server.enabled { "ok" } else { "muted" }),
    ) <| [
      text(if server.enabled { "enabled" } else { "disabled" }),
    ],
  )
  children.push(div(class=registry_head_class()) <| head)
  children.push(
    span(id="mcp-url-" + index.to_string(), class=registry_url_class()) <| [
      text(server.url),
    ],
  )
  let tool_title = mcp_tool_names(server.tools)
  let tool_fact = span(
    id="mcp-tools-count-" + index.to_string(),
    class=registry_fact_class(),
    dyn_attrs=[("title", attr_static(tool_title))],
  ) <| [
    text(mcp_tools_count_text(server.tools.length())),
  ]
  children.push(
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
        text(mcp_credential_text(server.has_credential)),
      ],
      tool_fact,
      span(id="mcp-sessions-" + index.to_string(), class=registry_fact_class()) <| [
        text(mcp_sessions_text(server.sessions)),
      ],
    ],
  )
  children.push(
    div(class=registry_actions_class()) <| [
      button(
        id="mcp-edit-" + index.to_string(),
        class=download_button_class(),
        disabled=busy,
        dyn_attrs=[
          (
            "title",
            attr_static(
              "Edit this MCP server's URL, auth, tools, allowlist, enabled state or token",
            ),
          ),
        ],
        on=events().click(fn(_) { app.open_mcp_edit(server.name) }),
      ) <| [
        text("Edit"),
      ],
      button(
        id="mcp-delete-" + index.to_string(),
        class=delete_button_class(),
        disabled=busy,
        dyn_attrs=[
          (
            "title",
            attr_static(
              "Delete this MCP server and its stored credential reference",
            ),
          ),
        ],
        on=events().click(fn(_) { app.delete_mcp(server.name) }),
      ) <| [
        text(if deleting { "Deleting…" } else { "Delete" }),
      ],
    ],
  )
  li(
    id="mcp-" + index.to_string(),
    class=registry_card_class(false),
    dyn_attrs=[
      ("data-name", attr_static(server.name)),
      (
        "data-enabled",
        attr_static(if server.enabled { "true" } else { "false" }),
      ),
    ],
  ) <| children
}

///|
/// The MCP add/edit form: name (disabled on edit), URL, auth header (default `authorization`,
/// blank = public), write-only token/credential, optional tools JSON, optional sessions
/// allowlist (comma list, blank = all), enabled checkbox. Editing prefills everything except
/// the credential, which is never read back.
fn mcp_form(app : App) -> DomNode {
  let editing = app.mcp_editing.get()
  let is_edit = editing != ""
  let saving = app.mcp_acting.get() == "save"
  let busy = app.mcp_acting.get() != "" || app.mcp_loading.get()
  let title = if is_edit { "Edit MCP server" } else { "Add MCP server" }
  let key_placeholder = if is_edit {
    "Leave blank to keep the current token"
  } else {
    "Token / credential (optional; stored write-only)"
  }
  let key_hint = if is_edit {
    "The stored token is never shown. Leave it blank to keep it; enter a new value to replace it."
  } else {
    "The token is write-only: the console stores it and never returns or displays it."
  }
  let checked = app.mcp_enabled.get()
  let save_label = if saving {
    "Saving…"
  } else if is_edit {
    "Save changes"
  } else {
    "Add MCP server"
  }
  let children : Array[DomNode] = [
    p(id="mcp-form-title", class=registry_form_title_class()) <| [
      text(title),
    ],
    input(
      id="mcp-name",
      class=registry_field_class(),
      type_="text",
      placeholder="Server name (e.g. search)",
      value=app.mcp_name.val,
      disabled=is_edit || saving,
      dyn_attrs=[("aria-label", attr_static("MCP server name"))],
      on=events().input(fn(ev) {
        app.mcp_name.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="mcp-url",
      class=registry_field_class(),
      type_="text",
      placeholder="https://mcp.example.com/mcp",
      value=app.mcp_url.val,
      disabled=saving,
      dyn_attrs=[("aria-label", attr_static("MCP server URL"))],
      on=events().input(fn(ev) {
        app.mcp_url.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="mcp-auth-header",
      class=registry_field_class(),
      type_="text",
      placeholder="authorization (blank = public, no auth header)",
      value=app.mcp_auth_header.val,
      disabled=saving,
      dyn_attrs=[("aria-label", attr_static("MCP auth header"))],
      on=events().input(fn(ev) {
        app.mcp_auth_header.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="mcp-api-key",
      class=registry_field_class(),
      type_="password",
      placeholder=key_placeholder,
      value=app.mcp_key.val,
      disabled=saving,
      dyn_attrs=[
        ("aria-label", attr_static("MCP token / credential (write-only)")),
        ("autocomplete", attr_static("off")),
      ],
      on=events().input(fn(ev) {
        app.mcp_key.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    textarea(
      id="mcp-tools",
      class=registry_textarea_class(),
      placeholder="Tools JSON (optional): [{\"name\": \"search\", \"description\": \"...\"}] — leave blank to store the server with no tools",
      disabled=saving,
      dyn_attrs=[("aria-label", attr_static("MCP tools JSON (optional)"))],
      on=events().input(fn(ev) {
        app.mcp_tools.val = ev.target().as_any()._get("value").to_string()
      }),
    ) <| [
      text(app.mcp_tools.val),
    ],
    input(
      id="mcp-sessions",
      class=registry_field_class(),
      type_="text",
      placeholder="Sessions allowlist (optional): comma-separated session ids; blank = all sessions",
      value=app.mcp_sessions_text.val,
      disabled=saving,
      dyn_attrs=[
        ("aria-label", attr_static("MCP sessions allowlist (optional)")),
      ],
      on=events().input(fn(ev) {
        app.mcp_sessions_text.val = ev
          .target()
          .as_any()
          ._get("value")
          .to_string()
      }),
    ),
    div(class=registry_check_row_class()) <| [
      input(
        id="mcp-enabled",
        class=registry_check_class(),
        type_="checkbox",
        checked~,
        disabled=saving,
        dyn_attrs=[("aria-label", attr_static("Enabled"))],
        on=events().change(fn(ev) {
          let value = ev.target().as_any()._get("checked").to_string()
          app.mcp_enabled.set(value == "true")
        }),
      ),
      label(for_="mcp-enabled", class=registry_check_label_class()) <| [
        text("Enabled"),
      ],
    ],
    div(class=registry_form_actions_class()) <| [
      button(
        id="mcp-save",
        class=create_button_class(),
        disabled=busy,
        on=events().click(fn(_) { app.save_mcp() }),
      ) <| [
        text(save_label),
      ],
      button(
        id="mcp-cancel",
        class=cancel_button_class(),
        disabled=saving,
        on=events().click(fn(_) { app.close_mcp_form() }),
      ) <| [
        text("Cancel"),
      ],
    ],
  ]
  children.push(
    p(id="mcp-key-hint", class=registry_form_hint_class()) <| [
      text(key_hint),
    ],
  )
  children.push(
    p(id="mcp-tools-hint", class=registry_form_hint_class()) <| [
      text(
        "Adding a server stores it without any network probe. Tools may be left empty and supplied later; a re-edit replaces the stored list. Blank allowlist allows every session.",
      ),
    ],
  )
  div(id="mcp-form", class=registry_form_class()) <| children
}

///|
/// The right pane's MCP view: header (count, Add server, Refresh, Close), hint,
/// loading/empty/error/list states and the add/edit form.
fn mcp_view(app : App) -> DomNode {
  let list = app.mcp_servers.get()
  let loading = app.mcp_loading.get()
  let loaded = app.mcp_loaded.get()
  let error = app.mcp_error.get()
  let acting = app.mcp_acting.get()
  let form_open = app.mcp_form_open.get()
  let busy = acting != "" || loading
  let children : Array[DomNode] = []
  let actions : Array[DomNode] = []
  if !form_open {
    actions.push(
      button(
        id="mcp-add",
        class=create_button_class(),
        disabled=busy,
        on=events().click(fn(_) { app.open_mcp_add() }),
      ) <| [
        text("Add MCP server"),
      ],
    )
  }
  actions.push(
    button(
      id="mcp-refresh",
      class=cancel_button_class(),
      disabled=loading || acting != "",
      on=events().click(fn(_) { app.load_mcp() }),
    ) <| [
      text("Refresh"),
    ],
  )
  actions.push(
    button(
      id="mcp-close",
      class=cancel_button_class(),
      on=events().click(fn(_) { app.show_mcp.set(false) }),
    ) <| [
      text("Close"),
    ],
  )
  children.push(
    div(class=files_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("MCP servers"),
      ],
      span(id="mcp-count", class=count_class()) <| [
        text(list.length().to_string()),
      ],
      div(class=files_actions_class()) <| actions,
    ],
  )
  children.push(
    p(id="mcp-hint", class=registry_hint_class()) <| [
      text(
        "MCP servers are the external tool servers sessions may call. Adding one stores its URL, auth header, optional tool list and optional session allowlist without a network probe; tokens are write-only and never shown again.",
      ),
    ],
  )
  if error != "" {
    children.push(
      p(id="mcp-error", class=registry_notice_class()) <| [
        text(error),
      ],
    )
  } else if loading && list.length() == 0 {
    children.push(
      p(id="mcp-loading", class=registry_hint_class()) <| [
        text("Loading MCP servers…"),
      ],
    )
  } else if loaded && list.length() == 0 {
    children.push(
      p(id="mcp-empty", class=registry_hint_class()) <| [
        text(
          "No MCP servers yet. Add one below (with or without a tool list) to make its tools available to sessions.",
        ),
      ],
    )
  } else if loaded {
    let rows : Array[DomNode] = []
    for i, server in list {
      rows.push(mcp_card(app, i, server))
    }
    children.push(ul(id="mcp-servers", class=registry_list_class()) <| rows)
  } else {
    children.push(
      p(id="mcp-loading", class=registry_hint_class()) <| [
        text("Loading MCP servers…"),
      ],
    )
  }
  if form_open {
    children.push(mcp_form(app))
  }
  section(id="mcp-view", class=registry_view_class("mcp-view")) <| children
}

// ---------------------------------------------------------------------------------------
// Skills view
// ---------------------------------------------------------------------------------------

///|
/// One skill card: name, disabled badge (when applicable), description/excerpt, source fact
/// (`git <url> [@ ref]`), short commit with the full 40-hex commit in the title, and Delete.
fn skill_card(app : App, index : Int32, skill : SkillInfo) -> DomNode {
  let acting = app.skills_acting.get()
  let busy = acting != "" || app.skills_loading.get()
  let deleting = acting == "delete:" + skill.name
  let children : Array[DomNode] = []
  let head : Array[DomNode] = [
    span(class=registry_name_class()) <| [
      text(skill.name),
    ],
  ]
  if !skill.enabled {
    head.push(
      span(class=registry_badge_class("muted")) <| [
        text("disabled"),
      ],
    )
  }
  children.push(div(class=registry_head_class()) <| head)
  children.push(
    p(
      id="skill-description-" + index.to_string(),
      class=registry_description_class(),
    ) <| [
      text(skill_description_text(skill.description)),
    ],
  )
  children.push(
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
  )
  children.push(
    div(class=registry_actions_class()) <| [
      button(
        id="skill-delete-" + index.to_string(),
        class=delete_button_class(),
        disabled=busy,
        dyn_attrs=[
          (
            "title",
            attr_static(
              "Delete this skill record and its directory under <home>/skills/",
            ),
          ),
        ],
        on=events().click(fn(_) { app.delete_skill(skill.name) }),
      ) <| [
        text(if deleting { "Deleting…" } else { "Delete" }),
      ],
    ],
  )
  li(
    id="skill-" + index.to_string(),
    class=registry_card_class(false),
    dyn_attrs=[("data-name", attr_static(skill.name))],
  ) <| children
}

///|
/// The Git import form: repository URL (required), optional ref and optional skill name. It
/// stays visible beside the list; while an import runs the button reads "Importing…" and the
/// view says cloning may take a few seconds.
fn skill_import_form(app : App) -> DomNode {
  let acting = app.skills_acting.get()
  let importing = acting == "import"
  let busy = acting != "" || app.skills_loading.get()
  div(id="skill-import-form", class=registry_form_class()) <| [
    p(class=registry_form_title_class()) <| [
      text("Import skills from Git"),
    ],
    input(
      id="skill-url",
      class=registry_field_class(),
      type_="text",
      placeholder="https://host/owner/skills-repo.git",
      value=app.skill_url.val,
      disabled=importing,
      dyn_attrs=[("aria-label", attr_static("Skills repository URL"))],
      on=events().input(fn(ev) {
        app.skill_url.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="skill-ref",
      class=registry_field_class(),
      type_="text",
      placeholder="Branch, tag, or commit (optional)",
      value=app.skill_ref.val,
      disabled=importing,
      dyn_attrs=[
        ("aria-label", attr_static("Skills repository ref (optional)")),
      ],
      on=events().input(fn(ev) {
        app.skill_ref.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    input(
      id="skill-name",
      class=registry_field_class(),
      type_="text",
      placeholder="Only import this skill name (optional)",
      value=app.skill_name.val,
      disabled=importing,
      dyn_attrs=[("aria-label", attr_static("Skill name filter (optional)"))],
      on=events().input(fn(ev) {
        app.skill_name.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    div(class=registry_form_actions_class()) <| [
      button(
        id="skill-import",
        class=create_button_class(),
        disabled=busy,
        on=events().click(fn(_) { app.import_skills() }),
      ) <| [
        text(if importing { "Importing…" } else { "Import skills" }),
      ],
    ],
    p(class=registry_form_hint_class()) <| [
      text(
        "The console clones the repository, validates each skill directory (SKILL.md with a name and description) and copies it under its skill store. Skills are mounted read-only at /skills in every session; the model sees only the derived index and nothing is selected automatically.",
      ),
    ],
  ]
}

///|
/// The right pane's Skills view: header (count, Refresh, Close), the Freehand hint, the Git
/// import form, importing/loading/empty/error/list states and the skill cards.
fn skills_view(app : App) -> DomNode {
  let list = app.skills.get()
  let loading = app.skills_loading.get()
  let loaded = app.skills_loaded.get()
  let error = app.skills_error.get()
  let acting = app.skills_acting.get()
  let importing = acting == "import"
  let children : Array[DomNode] = []
  children.push(
    div(class=files_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("Skills"),
      ],
      span(id="skills-count", class=count_class()) <| [
        text(list.length().to_string()),
      ],
      div(class=files_actions_class()) <| [
        button(
          id="skills-refresh",
          class=cancel_button_class(),
          disabled=loading || acting != "",
          on=events().click(fn(_) { app.load_skills() }),
        ) <| [
          text("Refresh"),
        ],
        button(
          id="skills-close",
          class=cancel_button_class(),
          on=events().click(fn(_) { app.show_skills.set(false) }),
        ) <| [
          text("Close"),
        ],
      ],
    ],
  )
  children.push(
    p(id="skills-hint", class=registry_hint_class()) <| [
      text(
        "Skills are imported from Git by you, stored by the console and mounted read-only at /skills in every session. The host indexes them per run; the prompt only points at that index, so the model reads a skill only when it decides it needs one.",
      ),
    ],
  )
  children.push(skill_import_form(app))
  if importing {
    children.push(
      p(id="skills-importing", class=registry_hint_class()) <| [
        text(
          "Cloning and importing skills from Git… this can take a few seconds.",
        ),
      ],
    )
  }
  if error != "" {
    children.push(
      p(id="skills-error", class=registry_notice_class()) <| [
        text(error),
      ],
    )
  } else if loading && list.length() == 0 {
    children.push(
      p(id="skills-loading", class=registry_hint_class()) <| [
        text("Loading skills…"),
      ],
    )
  } else if loaded && list.length() == 0 {
    children.push(
      p(id="skills-empty", class=registry_hint_class()) <| [
        text(
          "No skills imported yet. Import them from a Git repository above; skills stay read-only to sessions.",
        ),
      ],
    )
  } else if loaded {
    let rows : Array[DomNode] = []
    for i, skill in list {
      rows.push(skill_card(app, i, skill))
    }
    children.push(ul(id="skills", class=registry_list_class()) <| rows)
  } else {
    children.push(
      p(id="skills-loading", class=registry_hint_class()) <| [
        text("Loading skills…"),
      ],
    )
  }
  section(id="skills-view", class=registry_view_class("skills-view")) <| children
}

// ---------------------------------------------------------------------------------------
// Toolhost view
// ---------------------------------------------------------------------------------------

///|
/// The right pane's Toolhost view: the console-managed toolhost's facts (mode, URL, image,
/// status, detail) and Start / Stop / Restart. Start and Stop disable when the state makes
/// them meaningless; an external toolhost (`LIMES_TOOLHOST_URL`) disables all three because
/// the console does not manage it. The detail sentence is always shown as text.
fn toolhost_view(app : App) -> DomNode {
  let info = app.toolhost.get()
  let loading = app.toolhost_loading.get()
  let loaded = app.toolhost_loaded.get()
  let error = app.toolhost_error.get()
  let acting = app.toolhost_acting.get()
  let busy = acting != "" || loading
  let children : Array[DomNode] = []
  children.push(
    div(class=files_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("Toolhost"),
      ],
      div(class=files_actions_class()) <| [
        button(
          id="toolhost-refresh",
          class=cancel_button_class(),
          disabled=loading || acting != "",
          on=events().click(fn(_) { app.load_toolhost() }),
        ) <| [
          text("Refresh"),
        ],
        button(
          id="toolhost-close",
          class=cancel_button_class(),
          on=events().click(fn(_) { app.show_toolhost.set(false) }),
        ) <| [
          text("Close"),
        ],
      ],
    ],
  )
  children.push(
    p(id="toolhost-hint", class=registry_hint_class()) <| [
      text(
        "The console manages the local toolhost container that serves active tool artifacts (model-proposed tools and DB tools) at /mcp/<name>. Active tools are served only while it runs. LIMES_TOOLHOST_URL points at an external toolhost the console does not start or stop.",
      ),
    ],
  )
  if error != "" {
    children.push(
      p(id="toolhost-error", class=registry_notice_class()) <| [
        text(error),
      ],
    )
  }
  match info {
    Some(value) => {
      let status = toolhost_status_text(value.status)
      let tone = toolhost_status_tone(value.status)
      children.push(
        div(class=registry_facts_class()) <| [
          span(
            id="toolhost-status",
            class=registry_badge_class(tone),
            dyn_attrs=[("data-status", attr_static(value.status))],
          ) <| [
            text(status),
          ],
          span(id="toolhost-mode", class=registry_fact_class()) <| [
            text("mode: " + toolhost_mode_text(value.mode)),
          ],
          span(id="toolhost-url", class=registry_fact_class()) <| [
            text(toolhost_url_text(value.url)),
          ],
          span(id="toolhost-image", class=registry_fact_class()) <| [
            text(toolhost_image_text(value.image)),
          ],
        ],
      )
      if value.detail != "" {
        children.push(
          p(id="toolhost-detail", class=registry_detail_class()) <| [
            text(value.detail),
          ],
        )
      }
    }
    None =>
      if loading {
        children.push(
          p(id="toolhost-loading", class=registry_hint_class()) <| [
            text("Loading toolhost status…"),
          ],
        )
      } else if error == "" && loaded {
        children.push(
          p(id="toolhost-empty", class=registry_hint_class()) <| [
            text("No toolhost status was reported."),
          ],
        )
      } else if error == "" {
        children.push(
          p(id="toolhost-loading", class=registry_hint_class()) <| [
            text("Loading toolhost status…"),
          ],
        )
      }
  }
  children.push(
    div(id="toolhost-actions", class=registry_actions_spaced_class()) <| [
      button(
        id="toolhost-start",
        class=create_button_class(),
        disabled=!toolhost_can_start(info, busy),
        dyn_attrs=[("title", attr_static(toolhost_start_title(info, busy)))],
        on=events().click(fn(_) { app.toolhost_action("start") }),
      ) <| [
        text(if acting == "start" { "Starting…" } else { "Start" }),
      ],
      button(
        id="toolhost-stop",
        class=delete_button_class(),
        disabled=!toolhost_can_stop(info, busy),
        dyn_attrs=[("title", attr_static(toolhost_stop_title(info, busy)))],
        on=events().click(fn(_) { app.toolhost_action("stop") }),
      ) <| [
        text(if acting == "stop" { "Stopping…" } else { "Stop" }),
      ],
      button(
        id="toolhost-restart",
        class=download_button_class(),
        disabled=!toolhost_can_restart(info, busy),
        dyn_attrs=[("title", attr_static(toolhost_restart_title(info, busy)))],
        on=events().click(fn(_) { app.toolhost_action("restart") }),
      ) <| [
        text(if acting == "restart" { "Restarting…" } else { "Restart" }),
      ],
    ],
  )
  section(id="toolhost-view", class=registry_view_class("toolhost-view")) <| children
}
