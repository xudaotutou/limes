///|
/// Person-managed registries API (ADR 0035): LLM providers, MCP servers, secrets, skills
/// and the managed toolhost.
///
/// All endpoints live under `/api/`, use the single person bearer token (auth, 404/405 and
/// the exact-path router live in `dispatch.mbt`/`routes.mbt`), and never render a secret
/// value. Secret values are written only through `console/durable/secrets.mbt`; this file
/// computes metadata (id, kind, label, SHA-256 fingerprint) and stores it via `console/repo`.
/// Provider/MCP credential changes are audited as part of their own create/update actions;
/// standalone secrets are audited as `secret_set`/`secret_delete`.
///
/// Audit rule (matching `/api/projects`): reads are unaudited; body/validation failures are
/// refused before the store action and are not audited; a store or lifecycle failure after
/// validation is audited with `ok = false` and a missing row on update/delete is audited
/// with `ok = false`. `session` is `""` for registry actions and the session id for the
/// per-session provider override.

///|
const MAX_REGISTRY_NAME_BYTES : Int32 = 64

///|
const MAX_SECRET_KIND_BYTES : Int32 = 64

///|
const MAX_SECRET_LABEL_BYTES : Int32 = 128

// --- small JSON / validation helpers ----------------------------------------------------

///|
/// A provider or MCP server name: non-empty, at most 64 bytes, [A-Za-z0-9] first then
/// [A-Za-z0-9_.-]. Reserved MCP names (`limes_control`, `limes_tool_*`) are refused
/// separately.
fn registry_name_is_valid(name : String) -> Bool {
  let chars = name.to_array()
  if chars.length() == 0 || chars.length() > MAX_REGISTRY_NAME_BYTES {
    return false
  }
  let first = chars[0]
  let first_ok = (first >= 'a' && first <= 'z') ||
    (first >= 'A' && first <= 'Z') ||
    (first >= '0' && first <= '9')
  if !first_ok {
    return false
  }
  for ch in chars {
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '_' ||
      ch == '-' ||
      ch == '.'
    if !ok {
      return false
    }
  }
  true
}

///|
/// Whether an MCP server name is reserved for the console (`limes_control` or
/// `limes_tool_*`).
fn mcp_server_name_is_reserved(name : String) -> Bool {
  name == "limes_control" || name.has_prefix("limes_tool_")
}

///|
/// Whether a provider/MCP URL is an `http://` or `https://` URL with a host and no
/// whitespace or control characters. No network probe is made.
fn registry_url_is_valid(url : String) -> Bool {
  let rest = if url.has_prefix("https://") {
    url[8:].to_owned()
  } else if url.has_prefix("http://") {
    url[7:].to_owned()
  } else {
    return false
  }
  if rest.length() == 0 || url.length() > 2048 {
    return false
  }
  // The authority (host[:port]) before any path/query/fragment must be non-empty:
  // `https:///v1` or `http://?x` are not usable provider/MCP URLs.
  let chars = rest.to_array()
  let mut authority_end = chars.length()
  for i in 0..<chars.length() {
    let ch = chars[i]
    if ch == '/' || ch == '?' || ch == '#' {
      authority_end = i
      break
    }
  }
  if authority_end == 0 {
    return false
  }
  for ch in url {
    let code = ch.to_int()
    if code <= 0x20 || code == 0x7f {
      return false
    }
  }
  true
}

///|
/// Whether `text` is safe for a single-line registry field (label/kind/auth header): no
/// control characters, at most `limit` bytes.
fn registry_text_is_safe(text : String, limit : Int32) -> Bool {
  if text.length() > limit {
    return false
  }
  for ch in text {
    if ch.is_control() || ch == '\u{0}' {
      return false
    }
  }
  true
}

///|
fn registry_body_prefix(what : String) -> String {
  "body must be a JSON object for " + what
}

///|
async fn registry_json_object(
  req : @moonback.Request,
  what : String,
) -> Result[Map[String, @json.Json], ApiError] {
  let prefix = registry_body_prefix(what)
  let raw = match read_json_body(req, prefix) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match raw {
    @json.Json::Object(fields) => Ok(fields)
    _ =>
      Err(
        api_reject(
          prefix, "Failed to deserialize the JSON body into the target type: expected a JSON object",
        ),
      )
  }
}

///|
/// Optional string field: absent or null -> None; a string -> Some; anything else is a
/// 400 naming the field.
fn registry_opt_string(
  fields : Map[String, @json.Json],
  key : String,
) -> Result[String?, String] {
  match fields.get(key) {
    None | Some(@json.Json::Null) => Ok(None)
    Some(@json.Json::String(value)) => Ok(Some(value))
    Some(_) => Err("field \"" + key + "\" must be a string")
  }
}

///|
/// Optional boolean field: absent or null -> None; a bool -> Some; anything else is a 400.
fn registry_opt_bool(
  fields : Map[String, @json.Json],
  key : String,
) -> Result[Bool?, String] {
  match fields.get(key) {
    None | Some(@json.Json::Null) => Ok(None)
    Some(@json.Json::True) => Ok(Some(true))
    Some(@json.Json::False) => Ok(Some(false))
    Some(_) => Err("field \"" + key + "\" must be a boolean")
  }
}

///|
/// Optional `api_tags` field: absent/null -> None; an array of non-empty strings -> Some;
/// anything else is a 400.
fn registry_opt_tags(
  fields : Map[String, @json.Json],
) -> Result[Array[String]?, String] {
  match fields.get("api_tags") {
    None | Some(@json.Json::Null) => Ok(None)
    Some(@json.Json::Array(items)) => {
      if items.length() > 32 {
        return Err("api_tags may carry at most 32 entries")
      }
      let tags : Array[String] = []
      for item in items {
        match item {
          @json.Json::String(value) => {
            let tag = value.trim().to_owned()
            if tag.length() == 0 {
              return Err("api_tags entries must be non-empty strings")
            }
            if !registry_text_is_safe(tag, 64) {
              return Err(
                "api_tags entry " +
                rust_quote(tag) +
                " is too long or has control characters",
              )
            }
            tags.push(tag)
          }
          _ => return Err("api_tags must be an array of strings")
        }
      }
      Ok(Some(tags))
    }
    Some(_) => Err("api_tags must be an array of strings")
  }
}

///|
fn registry_tags_json(api_tags_json : String) -> @json.Json {
  let parsed = @json.parse(api_tags_json) catch {
    _ => return @json.Json::array([])
  }
  match parsed {
    @json.Json::Array(items) => @json.Json::array(items)
    _ => @json.Json::array([])
  }
}

///|
fn registry_style_is_valid(style : String) -> Bool {
  style == "openai" || style == "anthropic" || style == "auto"
}

///|
fn registry_error_text(error : String) -> ApiError {
  api_error(400, error)
}

// --- credential inputs ------------------------------------------------------------------

///|
/// What a create/update body asks for regarding the credential:
///   - `Keep`: field omitted (update keeps the current `credential_ref`; create has none);
///   - `Clear`: explicit `null`;
///   - `Inline`: `credential: {label?, value}` -> create a new secret;
///   - `Reference`: `credential_ref: "sec_..."` -> reference an existing secret.
priv enum CredentialInput {
  Keep
  Clear
  Inline(String, String)
  Reference(String)
}

///|
/// Parse the mutually-exclusive `credential` / `credential_ref` fields. Giving both is a
/// 400; so is a malformed object or a non-secret id. `default_label` is the label an inline
/// secret gets when `label` is omitted (the provider/MCP server name).
fn registry_parse_credential(
  fields : Map[String, @json.Json],
  default_label : String,
) -> Result[CredentialInput, ApiError] {
  let has_credential = fields.get("credential") is Some(_)
  let has_ref = fields.get("credential_ref") is Some(_)
  if has_credential && has_ref {
    return Err(
      api_error(
        400, "give either \"credential\" or \"credential_ref\", not both",
      ),
    )
  }
  if has_credential {
    match fields.get("credential") {
      None => Ok(CredentialInput::Keep)
      Some(@json.Json::Null) => Ok(CredentialInput::Clear)
      Some(@json.Json::Object(obj)) => {
        let label = match obj.get("label") {
          None | Some(@json.Json::Null) => default_label
          Some(@json.Json::String(value)) => {
            let trimmed = value.trim().to_owned()
            let resolved = if trimmed.length() == 0 {
              default_label
            } else {
              trimmed
            }
            if !registry_text_is_safe(resolved, MAX_SECRET_LABEL_BYTES) {
              return Err(
                api_error(
                  400, "credential label is too long or has control characters",
                ),
              )
            }
            resolved
          }
          Some(_) =>
            return Err(api_error(400, "credential label must be a string"))
        }
        let value = match obj.get("value") {
          Some(@json.Json::String(value)) if value.trim().length() > 0 => value
          Some(@json.Json::String(_)) =>
            return Err(api_error(400, "credential value must not be empty"))
          Some(_) =>
            return Err(api_error(400, "credential value must be a string"))
          None =>
            return Err(api_error(400, "credential needs a \"value\" string"))
        }
        Ok(CredentialInput::Inline(label, value))
      }
      Some(_) =>
        Err(
          api_error(400, "credential must be a {label?, value} object or null"),
        )
    }
  } else if has_ref {
    match fields.get("credential_ref") {
      None => Ok(CredentialInput::Keep)
      Some(@json.Json::Null) => Ok(CredentialInput::Clear)
      Some(@json.Json::String(value)) =>
        if @durable.is_secret_id(value) {
          Ok(CredentialInput::Reference(value))
        } else {
          Err(
            api_error(
              400, "credential_ref must be a secret id (sec_ followed by 24 lowercase hex characters)",
            ),
          )
        }
      Some(_) =>
        Err(api_error(400, "credential_ref must be a secret id string or null"))
    }
  } else {
    Ok(CredentialInput::Keep)
  }
}

///|
/// The resolved credential for one create/update: the `credential_ref` to store (None =
/// none) and, when an inline secret was created here, its id so a later store failure can
/// clean the orphan secret up again.
priv struct ResolvedCredential {
  ref : String?
  created_id : String?
}

///|
fn registry_fresh_secret_id(home : String) -> Result[String, String] {
  let mut attempt = 0
  while attempt < 8 {
    let id = @launcher.random_id("sec_")
    match @repo.get_secret(home, id) {
      Ok(None) => return Ok(id)
      Ok(Some(_)) => ()
      Err(error) => return Err(error)
    }
    attempt += 1
  }
  Err("could not allocate a unique secret id")
}

///|
/// Resolve a credential input into the ref to store. `Inline` writes the secret file through
/// the durable secret store and inserts its metadata row; `Reference` verifies the secret
/// exists; `Clear` returns `None`; `Keep` returns `old_ref`.
async fn registry_resolve_credential(
  state : ServerState,
  kind : String,
  input : CredentialInput,
  old_ref : String?,
) -> Result[ResolvedCredential, ApiError] {
  let home = state.config.home
  match input {
    CredentialInput::Keep => Ok({ ref: old_ref, created_id: None, })
    CredentialInput::Clear => Ok({ ref: None, created_id: None, })
    CredentialInput::Reference(id) =>
      match @repo.get_secret(home, id) {
        Ok(Some(_)) => Ok({ ref: Some(id), created_id: None, })
        Ok(None) => Err(api_error(400, "no secret with id " + rust_quote(id)))
        Err(error) =>
          Err(api_error(500, "could not read secret metadata: " + error))
      }
    CredentialInput::Inline(label, value) => {
      let id = match registry_fresh_secret_id(home) {
        Ok(value) => value
        Err(error) => {
          @core.record(
            home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_SET,
            "",
            false,
            detail=audit_detail_secret("", kind, label),
          )
          return Err(api_error(500, "could not allocate a secret id: " + error))
        }
      }
      let now = @launcher.now_seconds()
      let fingerprint = @launcher.sha256_hex(@utf8.encode(value))
      match @durable.secret_write(state.config.secrets_dir, id, value) {
        Ok(_) => ()
        Err(error) => {
          @core.record(
            home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_SET,
            "",
            false,
            detail=audit_detail_secret(id, kind, label),
          )
          return Err(api_error(500, "could not store the secret: " + error))
        }
      }
      let row : @repo.SecretRecord = {
        id,
        kind,
        label,
        fingerprint,
        created_at: now,
        updated_at: now,
      }
      match @repo.upsert_secret(home, row) {
        Ok(_) => {
          // Inline credentials are a person write too: record secret_set so every secret
          // (standalone or created by a provider/MCP credential) has a matching audit row.
          @core.record(
            home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_SET,
            "",
            true,
            detail=audit_detail_secret(id, kind, label),
          )
          Ok({ ref: Some(id), created_id: Some(id), })
        }
        Err(error) => {
          match @durable.secret_delete(state.config.secrets_dir, id) {
            Ok(_) => ()
            Err(cleanup) =>
              eprintln(
                "limes-console: warning: could not remove the orphan secret file: " +
                cleanup,
              )
          }
          @core.record(
            home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_SET,
            "",
            false,
            detail=audit_detail_secret(id, kind, label),
          )
          Err(api_error(500, "could not store the secret metadata: " + error))
        }
      }
    }
  }
}

///|
/// Best-effort cleanup of a secret created by an inline credential whose owner row could
/// not be saved: delete the metadata row (if no owner references it) and then the file.
async fn registry_cleanup_created_secret(
  state : ServerState,
  created_id : String?,
) -> Unit {
  match created_id {
    None => ()
    Some(id) => {
      let detail = match @repo.get_secret(state.config.home, id) {
        Ok(Some(row)) => audit_detail_secret(row.id, row.kind, row.label)
        _ => audit_detail_secret_id(id)
      }
      match @repo.delete_secret(state.config.home, id) {
        Ok(true) => {
          match @durable.secret_delete(state.config.secrets_dir, id) {
            Ok(_) => ()
            Err(error) =>
              eprintln(
                "limes-console: warning: could not remove the orphan secret file: " +
                error,
              )
          }
          @core.record(
            state.config.home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_DELETE,
            "",
            true,
            detail~,
          )
        }
        Ok(false) => ()
        Err(error) => {
          eprintln(
            "limes-console: warning: could not clean up the orphan secret metadata: " +
            error,
          )
          @core.record(
            state.config.home,
            state.config.auth.token_user,
            @core.ACTION_SECRET_DELETE,
            "",
            false,
            detail~,
          )
        }
      }
    }
  }
}

// --- views ------------------------------------------------------------------------------

///|
/// Whether a `credential_ref` still has a usable value file: `none` when no ref is set,
/// otherwise `ok`/`missing`/`symlink`/`not-regular`/`invalid-id`/`no-dir` from the shared
/// secret-store check. Lets the UI show "credential set" without lying after a DB-only
/// restore; never exposes the value or path.
fn credential_health(secrets_dir : String, ref : String?) -> String {
  match ref {
    Some(id) if id.trim().length() > 0 =>
      @core.secret_health(secrets_dir, id.trim().to_owned())
    _ => "none"
  }
}

///|
fn provider_json(secrets_dir : String, row : @repo.ProviderEntry) -> @json.Json {
  let has_credential = match row.credential_ref {
    Some(_) => true
    None => false
  }
  Json::object({
    "name": Json::string(row.name),
    "base_url": Json::string(row.base_url),
    "style": Json::string(row.style),
    "api_tags": registry_tags_json(row.api_tags_json),
    "anthropic_version": json_opt_string(row.anthropic_version),
    "has_credential": Json::boolean(has_credential),
    "credential_health": Json::string(
      credential_health(secrets_dir, row.credential_ref),
    ),
    "is_default": Json::boolean(row.is_default),
    "enabled": Json::boolean(row.enabled),
    "created_at": json_int64(row.created_at),
    "updated_at": json_int64(row.updated_at),
  })
}

///|
fn server_name_list_json(sessions : Array[String]) -> @json.Json {
  let items : Array[@json.Json] = []
  for session in sessions {
    items.push(Json::string(session))
  }
  Json::array(items)
}

///|
fn mcp_server_json(
  secrets_dir : String,
  row : @repo.McpServerEntry,
  allowlist : Array[String],
) -> Result[@json.Json, String] {
  let tools_value = @json.parse(row.tools_json) catch {
    _ => return Err("MCP server \"" + row.name + "\" has unreadable tools_json")
  }
  let tools = match tools_value {
    @json.Json::Array(items) => items
    _ =>
      return Err("MCP server \"" + row.name + "\" has a non-array tools_json")
  }
  let artifact = match row.artifact_json {
    None => Json::null()
    Some(text) => {
      let parsed = @json.parse(text) catch {
        _ =>
          return Err(
            "MCP server \"" + row.name + "\" has unreadable artifact_json",
          )
      }
      parsed
    }
  }
  let has_credential = match row.credential_ref {
    Some(_) => true
    None => false
  }
  let sessions : @json.Json = if allowlist.length() == 0 {
    Json::null()
  } else {
    server_name_list_json(allowlist)
  }
  Ok(
    Json::object({
      "name": Json::string(row.name),
      "url": Json::string(row.url),
      "auth_header": Json::string(row.auth_header),
      "has_credential": Json::boolean(has_credential),
      "credential_health": Json::string(
        credential_health(secrets_dir, row.credential_ref),
      ),
      "tools": Json::array(tools),
      "artifact": artifact,
      "enabled": Json::boolean(row.enabled),
      "sessions": sessions,
      "created_at": json_int64(row.created_at),
      "updated_at": json_int64(row.updated_at),
    }),
  )
}

///|
fn skill_json(row : @repo.SkillRecord) -> @json.Json {
  Json::object({
    "name": Json::string(row.name),
    "description": Json::string(row.description),
    "source": Json::string(row.source),
    "source_url": Json::string(row.source_url),
    "source_ref": json_opt_string(row.source_ref),
    "commit": Json::string(row.commit),
    "manifest_sha256": Json::string(row.manifest_sha256),
    "enabled": Json::boolean(row.enabled),
    "created_at": json_int64(row.created_at),
    "updated_at": json_int64(row.updated_at),
  })
}

///|
fn secret_json(secrets_dir : String, row : @repo.SecretRecord) -> @json.Json {
  let health = @core.secret_health(secrets_dir, row.id)
  Json::object({
    "id": Json::string(row.id),
    "kind": Json::string(row.kind),
    "label": Json::string(row.label),
    "fingerprint": Json::string(row.fingerprint),
    "available": Json::boolean(health == "ok"),
    "problem": Json::string(if health == "ok" { "" } else { health }),
    "created_at": json_int64(row.created_at),
    "updated_at": json_int64(row.updated_at),
  })
}

///|
fn toolhost_json(row : @repo.ToolhostRecord) -> @json.Json {
  Json::object({
    "mode": Json::string(row.mode),
    "url": Json::string(row.url),
    "image": Json::string(row.image),
    "status": Json::string(row.status),
    "detail": Json::string(row.detail),
    "updated_at": json_int64(row.updated_at),
  })
}

// --- provider handlers ------------------------------------------------------------------

///|
async fn handle_providers_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let _ = who
  let rows = match @repo.list_providers(state.config.home) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read providers: " + error))
  }
  let items : Array[@json.Json] = []
  let mut default : String? = None
  for row in rows {
    if row.is_default {
      default = Some(row.name)
    }
    items.push(provider_json(state.config.secrets_dir, row))
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({
      "providers": Json::array(items),
      "default": json_opt_string(default),
    }),
  )
  Ok(())
}

///|
/// Parse the common provider body. `base_url` is required on create and optional on
/// update; every other field is optional and its absence means "use the default on
/// create, keep on update".
priv struct ProviderBody {
  name : String?
  base_url : String?
  style : String?
  api_tags : Array[String]?
  anthropic_set : Bool
  anthropic_version : String?
  enabled : Bool?
  make_default : Bool?
  credential : CredentialInput
}

///|
fn parse_provider_body(
  fields : Map[String, @json.Json],
  default_label : String,
) -> Result[ProviderBody, ApiError] {
  let name = match registry_opt_string(fields, "name") {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let base_url : String? = match registry_opt_string(fields, "base_url") {
    Ok(None) => None
    Ok(Some(value)) => {
      let trimmed = value.trim().to_owned()
      if !registry_url_is_valid(trimmed) {
        return Err(
          api_error(
            400, "provider base_url must be an http:// or https:// URL without whitespace",
          ),
        )
      }
      Some(trimmed)
    }
    Err(error) => return Err(registry_error_text(error))
  }
  let style = match registry_opt_string(fields, "style") {
    Ok(None) => None
    Ok(Some(value)) => {
      let normalized = value.trim().to_owned()
      if !registry_style_is_valid(normalized) {
        return Err(
          api_error(
            400, "provider style must be \"openai\", \"anthropic\" or \"auto\"",
          ),
        )
      }
      Some(normalized)
    }
    Err(error) => return Err(registry_error_text(error))
  }
  let api_tags = match registry_opt_tags(fields) {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let anthropic_set = match fields.get("anthropic_version") {
    Some(_) => true
    None => false
  }
  let anthropic_version : String? = match fields.get("anthropic_version") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        return Err(
          api_error(
            400, "provider anthropic_version must not be empty; use null to clear it",
          ),
        )
      }
      if !registry_text_is_safe(trimmed, 64) {
        return Err(
          api_error(
            400, "provider anthropic_version is too long or has control characters",
          ),
        )
      }
      Some(trimmed)
    }
    Some(_) =>
      return Err(
        api_error(400, "provider anthropic_version must be a string or null"),
      )
  }
  let enabled = match registry_opt_bool(fields, "enabled") {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let make_default = match registry_opt_bool(fields, "make_default") {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let credential = match registry_parse_credential(fields, default_label) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok({
    name,
    base_url,
    style,
    api_tags,
    anthropic_set,
    anthropic_version,
    enabled,
    make_default,
    credential,
  })
}

///|
fn provider_body_name(body : ProviderBody) -> String? {
  match body.name {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
}

///|
async fn handle_provider_create(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let fields = match registry_json_object(req, "a provider") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let peek_name = match registry_opt_string(fields, "name") {
    Ok(Some(raw)) => raw.trim().to_owned()
    _ => ""
  }
  let body = match parse_provider_body(fields, peek_name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let name = match provider_body_name(body) {
    Some(value) => value
    None => return Err(api_error(400, "provider \"name\" is required"))
  }
  if !registry_name_is_valid(name) {
    return Err(
      api_error(
        400,
        "provider name " +
        rust_quote(name) +
        " is invalid (1-64 bytes, [A-Za-z0-9] first, then [A-Za-z0-9_.-])",
      ),
    )
  }
  let home = state.config.home
  let existing = match @repo.list_providers(home) {
    Ok(rows) => rows
    Err(error) =>
      return Err(api_error(500, "could not read providers: " + error))
  }
  for row in existing {
    if row.name == name {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(
        api_error(409, "provider " + rust_quote(name) + " already exists"),
      )
    }
  }
  let base_url = match body.base_url {
    Some(value) => value
    None => return Err(api_error(400, "provider \"base_url\" is required"))
  }
  let now = @launcher.now_seconds()
  let resolved = match
    registry_resolve_credential(state, "provider", body.credential, None) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(error)
    }
  }
  let enabled = match body.enabled {
    Some(value) => value
    None => true
  }
  let mut has_default = false
  for row in existing {
    if row.is_default {
      has_default = true
    }
  }
  let make_default = match body.make_default {
    Some(value) => value
    None => false
  }
  let is_default = enabled && (make_default || !has_default)
  let style = match body.style {
    Some(value) => value
    None => "openai"
  }
  let tags_json = match body.api_tags {
    Some(tags) => server_name_list_json(tags).stringify()
    None => "[]"
  }
  let row : @repo.ProviderEntry = {
    name,
    base_url,
    style,
    api_tags_json: tags_json,
    anthropic_version: body.anthropic_version,
    credential_ref: resolved.ref,
    is_default,
    enabled,
    created_at: now,
    updated_at: now,
  }
  let saved = match @repo.upsert_provider(home, row) {
    Ok(value) => value
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(500, "could not create the provider: " + error))
    }
  }
  match @repo.ensure_default_provider(home, now) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not reconcile the default provider: " +
        error,
      )
  }
  let final_row = match @repo.get_provider(home, name) {
    Ok(Some(value)) => value
    _ => saved
  }
  let _ = reload_provider_control(state)
  @core.record(
    home,
    who.user,
    @core.ACTION_PROVIDER_CREATE,
    "",
    true,
    detail=audit_detail_name(name),
  )
  send_json_value(
    req,
    res,
    201,
    Json::object({
      "provider": provider_json(state.config.secrets_dir, final_row),
    }),
  )
  Ok(())
}

///|
async fn handle_provider_update(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  if !registry_name_is_valid(name) {
    return Err(
      api_error(
        400,
        "provider name " +
        rust_quote(name) +
        " is invalid (1-64 bytes, [A-Za-z0-9] first, then [A-Za-z0-9_.-])",
      ),
    )
  }
  let home = state.config.home
  let existing = match @repo.get_provider(home, name) {
    Ok(Some(value)) => value
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(404, "no provider named " + rust_quote(name)))
    }
    Err(error) =>
      return Err(api_error(500, "could not read provider: " + error))
  }
  let fields = match registry_json_object(req, "a provider") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let body = match parse_provider_body(fields, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match provider_body_name(body) {
    Some(other) =>
      if other != name {
        return Err(
          api_error(
            400,
            "provider body name " +
            rust_quote(other) +
            " does not match the path name " +
            rust_quote(name),
          ),
        )
      }
    None => ()
  }
  let now = @launcher.now_seconds()
  let resolved = match
    registry_resolve_credential(
      state,
      "provider",
      body.credential,
      existing.credential_ref,
    ) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(error)
    }
  }
  let base_url = match body.base_url {
    Some(value) => value
    None => existing.base_url
  }
  let enabled = match body.enabled {
    Some(value) => value
    None => existing.enabled
  }
  let make_default = match body.make_default {
    Some(value) => value
    None => false
  }
  let is_default = enabled && (existing.is_default || make_default)
  let style = match body.style {
    Some(value) => value
    None => existing.style
  }
  let tags_json = match body.api_tags {
    Some(tags) => server_name_list_json(tags).stringify()
    None => existing.api_tags_json
  }
  let anthropic_version : String? = if body.anthropic_set {
    body.anthropic_version
  } else {
    existing.anthropic_version
  }
  let row : @repo.ProviderEntry = {
    name,
    base_url,
    style,
    api_tags_json: tags_json,
    anthropic_version,
    credential_ref: resolved.ref,
    is_default,
    enabled,
    created_at: existing.created_at,
    updated_at: now,
  }
  match @repo.upsert_provider(home, row) {
    Ok(_) => ()
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(500, "could not update the provider: " + error))
    }
  }
  if !enabled {
    // A disabled provider is not selectable; clear stale per-session overrides so GET and
    // the lease control agree (the session follows the default) instead of keeping a row
    // that reports a provider the gateway will ignore.
    match @repo.clear_provider_sessions_for(home, name) {
      Ok(_) => ()
      Err(error) => {
        @core.record(
          home,
          who.user,
          @core.ACTION_PROVIDER_UPDATE,
          "",
          false,
          detail=audit_detail_name(name),
        )
        return Err(
          api_error(
            500,
            "could not clear the session provider overrides: " + error,
          ),
        )
      }
    }
  }
  match @repo.ensure_default_provider(home, now) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not reconcile the default provider: " +
        error,
      )
  }
  let final_row = match @repo.get_provider(home, name) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(
        api_error(
          500,
          "provider " + rust_quote(name) + " disappeared after the update",
        ),
      )
    Err(error) =>
      return Err(api_error(500, "could not read provider: " + error))
  }
  let _ = reload_provider_control(state)
  @core.record(
    home,
    who.user,
    @core.ACTION_PROVIDER_UPDATE,
    "",
    true,
    detail=audit_detail_name(name),
  )
  send_json_value(
    req,
    res,
    200,
    Json::object({
      "provider": provider_json(state.config.secrets_dir, final_row),
    }),
  )
  Ok(())
}

///|
async fn handle_provider_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let _ = req
  if !registry_name_is_valid(name) {
    return Err(
      api_error(
        400,
        "provider name " +
        rust_quote(name) +
        " is invalid (1-64 bytes, [A-Za-z0-9] first, then [A-Za-z0-9_.-])",
      ),
    )
  }
  let home = state.config.home
  let now = @launcher.now_seconds()
  match @repo.delete_provider(home, name, now) {
    Ok(true) => {
      let _ = reload_provider_control(state)
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_DELETE,
        "",
        true,
        detail=audit_detail_name(name),
      )
      send_no_content(req, res)
      Ok(())
    }
    Ok(false) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      Err(api_error(404, "no provider named " + rust_quote(name)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      Err(api_error(500, "could not delete the provider: " + error))
    }
  }
}

///|
async fn handle_provider_default(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let now = @launcher.now_seconds()
  match @repo.set_default_provider(home, name, now) {
    Ok(_) => {
      let _ = reload_provider_control(state)
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        "",
        true,
        detail=audit_detail_provider_default(name),
      )
      send_json_value(
        req,
        res,
        200,
        Json::object({ "default": Json::string(name) }),
      )
      Ok(())
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        "",
        false,
        detail=audit_detail_provider_default(name),
      )
      if error.contains("does not exist") {
        Err(api_error(404, "no provider named " + rust_quote(name)))
      } else if error.contains("is disabled") {
        Err(api_error(409, "provider " + rust_quote(name) + " is disabled"))
      } else {
        Err(api_error(500, "could not set the default provider: " + error))
      }
    }
  }
}

///|
async fn handle_session_provider(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  session_id : String,
) -> Result[Unit, ApiError] {
  match @core.validate_session_id(session_id) {
    Ok(_) => ()
    Err(error) => return Err(api_error(400, error.message()))
  }
  if req.meth is @http.Get {
    match @repo.get_session_provider(state.config.home, session_id) {
      Ok(provider) => {
        // A stored override naming a disabled or vanished provider is not effective: the
        // lease control drops it and follows the default, so report that same answer.
        let effective : String? = match provider {
          Some(name) =>
            match @repo.get_provider(state.config.home, name) {
              Ok(Some(row)) => if row.enabled { Some(name) } else { None }
              Ok(None) => None
              Err(error) =>
                return Err(api_error(500, "could not read provider: " + error))
            }
          None => None
        }
        send_json_value(
          req,
          res,
          200,
          Json::object({
            "session": Json::string(session_id),
            "provider": json_opt_string(effective),
          }),
        )
      }
      Err(error) =>
        return Err(
          api_error(500, "could not read the session provider: " + error),
        )
    }
    return Ok(())
  }
  let fields = match registry_json_object(req, "a session provider override") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let home = state.config.home
  let provider : String? = match fields.get("provider") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        return Err(
          api_error(400, "session provider must be a provider name or null"),
        )
      }
      Some(trimmed)
    }
    Some(_) =>
      return Err(
        api_error(
          400, "session provider must be a provider name string or null",
        ),
      )
  }
  match provider {
    Some(name) =>
      match @repo.get_provider(home, name) {
        Ok(Some(row)) =>
          if !row.enabled {
            @core.record(
              home,
              who.user,
              @core.ACTION_PROVIDER_UPDATE,
              session_id,
              false,
              detail=audit_detail_provider_override(Some(name)),
            )
            return Err(
              api_error(409, "provider " + rust_quote(name) + " is disabled"),
            )
          }
        Ok(None) => {
          @core.record(
            home,
            who.user,
            @core.ACTION_PROVIDER_UPDATE,
            session_id,
            false,
            detail=audit_detail_provider_override(Some(name)),
          )
          return Err(api_error(404, "no provider named " + rust_quote(name)))
        }
        Err(error) => {
          @core.record(
            home,
            who.user,
            @core.ACTION_PROVIDER_UPDATE,
            session_id,
            false,
            detail=audit_detail_provider_override(Some(name)),
          )
          return Err(api_error(500, "could not read provider: " + error))
        }
      }
    None => ()
  }
  match @repo.set_session_provider(home, session_id, provider) {
    Ok(_) => {
      let _ = reload_provider_control(state)
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        session_id,
        true,
        detail=audit_detail_provider_override(provider),
      )
      send_json_value(
        req,
        res,
        200,
        Json::object({
          "session": Json::string(session_id),
          "provider": json_opt_string(provider),
        }),
      )
      Ok(())
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_PROVIDER_UPDATE,
        session_id,
        false,
        detail=audit_detail_provider_override(provider),
      )
      Err(api_error(500, "could not set the session provider: " + error))
    }
  }
}

// --- MCP server handlers ----------------------------------------------------------------

///|
/// What a create/update body asks for regarding the artifact metadata.
priv enum ArtifactUpdate {
  Keep
  Clear
  Set(@json.Json)
}

///|
/// What a create/update body asks for regarding the allowlist.
priv enum SessionsUpdate {
  Keep
  Set(Array[String])
}

///|
priv struct McpServerBody {
  name : String?
  url : String?
  auth_header : String?
  tools_json : String?
  artifact : ArtifactUpdate
  sessions : SessionsUpdate
  enabled : Bool?
  credential : CredentialInput
}

///|
/// The artifact name in an already validated artifact JSON value (None for no artifact or a
/// non-object/malformed value; callers validate before storing).
fn registry_artifact_name(value : @json.Json) -> String? {
  match value {
    @json.Json::Object(map) =>
      match map.get("name") {
        Some(@json.Json::String(name)) if name.length() > 0 => Some(name)
        _ => None
      }
    _ => None
  }
}

///|
/// Parse the artifact name out of stored artifact JSON, or None when absent/unreadable.
fn registry_artifact_name_of_json(text : String) -> String? {
  let parsed = @json.parse(text) catch { _ => return None }
  registry_artifact_name(parsed)
}

///|
/// Check that an MCP server about to be stored does not reuse an artifact name already
/// claimed by another enabled MCP server. `from_rows` refuses duplicate artifact names when
/// building the control; catching it here keeps a 200/201 response from hiding a row that
/// is silently absent from `/api/tools`, catalogs and leases.
fn registry_check_artifact_conflict(
  state : ServerState,
  server_name : String,
  artifact_json : String?,
  enabled : Bool,
) -> Result[Unit, ApiError] {
  if !enabled {
    return Ok(())
  }
  let artifact_name = match artifact_json {
    None => return Ok(())
    Some(text) =>
      match registry_artifact_name_of_json(text) {
        Some(name) => name
        None => return Ok(())
      }
  }
  let rows = match @repo.list_mcp_servers(state.config.home) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read MCP servers: " + error))
  }
  for row in rows {
    if row.name == server_name || !row.enabled {
      continue
    }
    let other_name = match row.artifact_json {
      None => None
      Some(text) => registry_artifact_name_of_json(text)
    }
    match other_name {
      Some(other) if other == artifact_name =>
        return Err(
          api_error(
            409,
            "artifact name " +
            rust_quote(artifact_name) +
            " is already used by MCP server " +
            rust_quote(row.name),
          ),
        )
      _ => ()
    }
  }
  Ok(())
}

///|
fn parse_mcp_body(
  fields : Map[String, @json.Json],
  default_label : String,
) -> Result[McpServerBody, ApiError] {
  let name = match registry_opt_string(fields, "name") {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let url = match registry_opt_string(fields, "url") {
    Ok(None) => None
    Ok(Some(raw)) => {
      let trimmed = raw.trim().to_owned()
      if !registry_url_is_valid(trimmed) {
        return Err(
          api_error(
            400, "MCP server url must be an http:// or https:// URL without whitespace",
          ),
        )
      }
      Some(trimmed)
    }
    Err(error) => return Err(registry_error_text(error))
  }
  let auth_header = match registry_opt_string(fields, "auth_header") {
    Ok(None) => None
    Ok(Some(raw)) => {
      let trimmed = raw.trim().to_owned()
      if !registry_text_is_safe(trimmed, 128) {
        return Err(
          api_error(
            400, "MCP server auth_header is too long or has control characters",
          ),
        )
      }
      Some(trimmed)
    }
    Err(error) => return Err(registry_error_text(error))
  }
  let server_label = match name {
    Some(raw) =>
      if raw.trim().length() > 0 {
        raw.trim().to_owned()
      } else {
        "(unnamed)"
      }
    None => "(unnamed)"
  }
  let tools_json : String? = match fields.get("tools") {
    None => None
    Some(@json.Json::Null) => Some("[]")
    Some(value) =>
      match @core.mcp_tools_from_json(value) {
        Ok(tools) => Some(@core.mcp_tools_to_json(tools).stringify())
        Err(error) => return Err(api_error(400, "invalid MCP tools: " + error))
      }
  }
  let artifact : ArtifactUpdate = match fields.get("artifact") {
    None => ArtifactUpdate::Keep
    Some(@json.Json::Null) => ArtifactUpdate::Clear
    Some(value) =>
      match @core.validate_artifact_meta(server_label, value) {
        Ok(_) => ArtifactUpdate::Set(value)
        Err(error) =>
          return Err(api_error(400, "invalid MCP artifact metadata: " + error))
      }
  }
  let sessions : SessionsUpdate = match fields.get("sessions") {
    None => SessionsUpdate::Keep
    Some(@json.Json::Null) => SessionsUpdate::Set([])
    Some(@json.Json::Array(items)) => {
      let list : Array[String] = []
      for item in items {
        match item {
          @json.Json::String(raw) => {
            let session = raw.trim().to_owned()
            match @core.validate_session_id(session) {
              Ok(_) => ()
              Err(error) =>
                return Err(
                  api_error(
                    400,
                    "invalid session id in sessions: " + error.message(),
                  ),
                )
            }
            let mut seen = false
            for prior in list {
              if prior == session {
                seen = true
              }
            }
            if !seen {
              list.push(session)
            }
          }
          _ =>
            return Err(
              api_error(400, "sessions must be an array of session id strings"),
            )
        }
      }
      list.sort_by(fn(left, right) { left.compare(right) })
      SessionsUpdate::Set(list)
    }
    Some(_) =>
      return Err(
        api_error(
          400, "sessions must be an array of session id strings or null",
        ),
      )
  }
  let enabled = match registry_opt_bool(fields, "enabled") {
    Ok(value) => value
    Err(error) => return Err(registry_error_text(error))
  }
  let credential = match registry_parse_credential(fields, default_label) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok({
    name,
    url,
    auth_header,
    tools_json,
    artifact,
    sessions,
    enabled,
    credential,
  })
}

///|
fn mcp_server_body_name(body : McpServerBody) -> String? {
  match body.name {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
}

///|
fn validate_mcp_server_name(name : String) -> Result[Unit, ApiError] {
  if mcp_server_name_is_reserved(name) {
    return Err(
      api_error(
        400,
        "MCP server name " +
        rust_quote(name) +
        " is reserved for the console (limes_control and limes_tool_* are refused)",
      ),
    )
  }
  if !registry_name_is_valid(name) {
    return Err(
      api_error(
        400,
        "MCP server name " +
        rust_quote(name) +
        " is invalid (1-64 bytes, [A-Za-z0-9] first, then [A-Za-z0-9_.-])",
      ),
    )
  }
  Ok(())
}

///|
async fn handle_mcp_servers_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let _ = who
  let home = state.config.home
  let rows = match @repo.list_mcp_servers(home) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read MCP servers: " + error))
  }
  let items : Array[@json.Json] = []
  for row in rows {
    let allowlist = match @repo.list_mcp_server_allowlist(home, row.name) {
      Ok(value) => value
      Err(error) =>
        return Err(
          api_error(500, "could not read the MCP server allowlist: " + error),
        )
    }
    let value = match
      mcp_server_json(state.config.secrets_dir, row, allowlist) {
      Ok(value) => value
      Err(error) => return Err(api_error(500, error))
    }
    items.push(value)
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({ "servers": Json::array(items) }),
  )
  Ok(())
}

///|
async fn handle_mcp_server_create(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let fields = match registry_json_object(req, "an MCP server") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let peek_name = match registry_opt_string(fields, "name") {
    Ok(Some(raw)) => raw.trim().to_owned()
    _ => ""
  }
  let body = match parse_mcp_body(fields, peek_name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let name = match mcp_server_body_name(body) {
    Some(value) => value
    None => return Err(api_error(400, "MCP server \"name\" is required"))
  }
  match validate_mcp_server_name(name) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let home = state.config.home
  match @repo.get_mcp_server(home, name) {
    Ok(Some(_)) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(
        api_error(409, "MCP server " + rust_quote(name) + " already exists"),
      )
    }
    Ok(None) => ()
    Err(error) =>
      return Err(api_error(500, "could not read MCP servers: " + error))
  }
  let url = match body.url {
    Some(value) => value
    None => return Err(api_error(400, "MCP server \"url\" is required"))
  }
  let auth_header = match body.auth_header {
    Some(value) => value
    None => "authorization"
  }
  let tools_json = match body.tools_json {
    Some(value) => value
    None => "[]"
  }
  let artifact_json : String? = match body.artifact {
    ArtifactUpdate::Set(value) => Some(value.stringify())
    _ => None
  }
  let sessions = match body.sessions {
    SessionsUpdate::Set(list) => list
    SessionsUpdate::Keep => []
  }
  let enabled = match body.enabled {
    Some(value) => value
    None => true
  }
  let now = @launcher.now_seconds()
  let resolved = match
    registry_resolve_credential(state, "mcp", body.credential, None) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(error)
    }
  }
  let row : @repo.McpServerEntry = {
    name,
    url,
    auth_header,
    credential_ref: resolved.ref,
    tools_json,
    artifact_json,
    enabled,
    created_at: now,
    updated_at: now,
  }
  match registry_check_artifact_conflict(state, name, artifact_json, enabled) {
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(error)
    }
    Ok(_) => ()
  }
  match @repo.upsert_mcp_server(home, row) {
    Ok(_) => ()
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_CREATE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(500, "could not create the MCP server: " + error))
    }
  }
  if sessions.length() > 0 {
    match @repo.set_mcp_server_allowlist(home, name, Some(sessions)) {
      Ok(_) => ()
      Err(error) => {
        let _ = @repo.delete_mcp_server(home, name)
        registry_cleanup_created_secret(state, resolved.created_id)
        @core.record(
          home,
          who.user,
          @core.ACTION_MCP_SERVER_CREATE,
          "",
          false,
          detail=audit_detail_name(name),
        )
        return Err(
          api_error(500, "could not save the MCP server allowlist: " + error),
        )
      }
    }
  }
  refresh_mcp_registry(state)
  let saved = match @repo.get_mcp_server(home, name) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(
        api_error(500, "MCP server " + rust_quote(name) + " disappeared"),
      )
    Err(error) =>
      return Err(api_error(500, "could not read MCP server: " + error))
  }
  let allowlist = match @repo.list_mcp_server_allowlist(home, name) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the MCP server allowlist: " + error),
      )
  }
  let view = match mcp_server_json(state.config.secrets_dir, saved, allowlist) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  @core.record(
    home,
    who.user,
    @core.ACTION_MCP_SERVER_CREATE,
    "",
    true,
    detail=audit_detail_name(name),
  )
  send_json_value(req, res, 201, Json::object({ "server": view }))
  Ok(())
}

///|
async fn handle_mcp_server_update(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let existing = match @repo.get_mcp_server(home, name) {
    Ok(Some(value)) => value
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_update_manual(name),
      )
      return Err(api_error(404, "no MCP server named " + rust_quote(name)))
    }
    Err(error) =>
      return Err(api_error(500, "could not read MCP server: " + error))
  }
  match validate_mcp_server_name(name) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let existing_allowlist = match @repo.list_mcp_server_allowlist(home, name) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the MCP server allowlist: " + error),
      )
  }
  let fields = match registry_json_object(req, "an MCP server") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let body = match parse_mcp_body(fields, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  match mcp_server_body_name(body) {
    Some(other) =>
      if other != name {
        return Err(
          api_error(
            400,
            "MCP server body name " +
            rust_quote(other) +
            " does not match the path name " +
            rust_quote(name),
          ),
        )
      }
    None => ()
  }
  let now = @launcher.now_seconds()
  let resolved = match
    registry_resolve_credential(
      state,
      "mcp",
      body.credential,
      existing.credential_ref,
    ) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_update_manual(name),
      )
      return Err(error)
    }
  }
  let url = match body.url {
    Some(value) => value
    None => existing.url
  }
  let auth_header = match body.auth_header {
    Some(value) => value
    None => existing.auth_header
  }
  let tools_json = match body.tools_json {
    Some(value) => value
    None => existing.tools_json
  }
  let artifact_json : String? = match body.artifact {
    ArtifactUpdate::Keep => existing.artifact_json
    ArtifactUpdate::Clear => None
    ArtifactUpdate::Set(value) => Some(value.stringify())
  }
  let sessions : Array[String] = match body.sessions {
    SessionsUpdate::Keep => existing_allowlist
    SessionsUpdate::Set(list) => list
  }
  let sessions_changed = match body.sessions {
    SessionsUpdate::Keep => false
    SessionsUpdate::Set(_) => true
  }
  let enabled = match body.enabled {
    Some(value) => value
    None => existing.enabled
  }
  let row : @repo.McpServerEntry = {
    name,
    url,
    auth_header,
    credential_ref: resolved.ref,
    tools_json,
    artifact_json,
    enabled,
    created_at: existing.created_at,
    updated_at: now,
  }
  match registry_check_artifact_conflict(state, name, artifact_json, enabled) {
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_update_manual(name),
      )
      return Err(error)
    }
    Ok(_) => ()
  }
  match @repo.upsert_mcp_server(home, row) {
    Ok(_) => ()
    Err(error) => {
      registry_cleanup_created_secret(state, resolved.created_id)
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_UPDATE,
        "",
        false,
        detail=audit_detail_mcp_update_manual(name),
      )
      return Err(api_error(500, "could not update the MCP server: " + error))
    }
  }
  if sessions_changed {
    let value : Array[String]? = if sessions.length() == 0 {
      None
    } else {
      Some(sessions)
    }
    match @repo.set_mcp_server_allowlist(home, name, value) {
      Ok(_) => ()
      Err(error) => {
        // Keep the previous row (and credential ref) when the allowlist cannot be stored;
        // a new inline secret created for this update is removed as well.
        let _ = @repo.upsert_mcp_server(home, existing)
        registry_cleanup_created_secret(state, resolved.created_id)
        @core.record(
          home,
          who.user,
          @core.ACTION_MCP_SERVER_UPDATE,
          "",
          false,
          detail=audit_detail_mcp_update_manual(name),
        )
        return Err(
          api_error(500, "could not save the MCP server allowlist: " + error),
        )
      }
    }
  }
  refresh_mcp_registry(state)
  let saved = match @repo.get_mcp_server(home, name) {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(
        api_error(500, "MCP server " + rust_quote(name) + " disappeared"),
      )
    Err(error) =>
      return Err(api_error(500, "could not read MCP server: " + error))
  }
  let allowlist = match @repo.list_mcp_server_allowlist(home, name) {
    Ok(value) => value
    Err(error) =>
      return Err(
        api_error(500, "could not read the MCP server allowlist: " + error),
      )
  }
  let view = match mcp_server_json(state.config.secrets_dir, saved, allowlist) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, error))
  }
  @core.record(
    home,
    who.user,
    @core.ACTION_MCP_SERVER_UPDATE,
    "",
    true,
    detail=audit_detail_mcp_update_manual(name),
  )
  send_json_value(req, res, 200, Json::object({ "server": view }))
  Ok(())
}

///|
async fn handle_mcp_server_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  match @repo.delete_mcp_server(home, name) {
    Ok(true) => {
      refresh_mcp_registry(state)
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_DELETE,
        "",
        true,
        detail=audit_detail_name(name),
      )
      send_no_content(req, res)
      Ok(())
    }
    Ok(false) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      Err(api_error(404, "no MCP server named " + rust_quote(name)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_MCP_SERVER_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      Err(api_error(500, "could not delete the MCP server: " + error))
    }
  }
}

// --- secret handlers --------------------------------------------------------------------

///|
async fn handle_secrets_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let _ = who
  let rows = match @repo.list_secrets(state.config.home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, "could not read secrets: " + error))
  }
  let items : Array[@json.Json] = []
  for row in rows {
    items.push(secret_json(state.config.secrets_dir, row))
  }
  send_json_value(
    req,
    res,
    200,
    Json::object({ "secrets": Json::array(items) }),
  )
  Ok(())
}

///|
async fn handle_secret_create(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let fields = match registry_json_object(req, "a secret") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let kind = match registry_opt_string(fields, "kind") {
    Ok(Some(raw)) => raw.trim().to_owned()
    Ok(None) => return Err(api_error(400, "secret \"kind\" is required"))
    Err(error) => return Err(registry_error_text(error))
  }
  if kind.length() == 0 || !registry_text_is_safe(kind, MAX_SECRET_KIND_BYTES) {
    return Err(
      api_error(
        400, "secret kind must be non-empty, at most 64 bytes and free of control characters",
      ),
    )
  }
  let label = match registry_opt_string(fields, "label") {
    Ok(None) => ""
    Ok(Some(raw)) => raw.trim().to_owned()
    Err(error) => return Err(registry_error_text(error))
  }
  if !registry_text_is_safe(label, MAX_SECRET_LABEL_BYTES) {
    return Err(
      api_error(
        400, "secret label must be at most 128 bytes and free of control characters",
      ),
    )
  }
  let home = state.config.home
  let value = match fields.get("value") {
    Some(@json.Json::String(value)) if value.trim().length() > 0 => value
    Some(@json.Json::String(_)) =>
      return Err(api_error(400, "secret \"value\" must not be empty"))
    Some(_) => return Err(api_error(400, "secret \"value\" must be a string"))
    None => return Err(api_error(400, "secret \"value\" is required"))
  }
  let id = match registry_fresh_secret_id(home) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not allocate a secret id: " + error))
  }
  let now = @launcher.now_seconds()
  let fingerprint = @launcher.sha256_hex(@utf8.encode(value))
  match @durable.secret_write(state.config.secrets_dir, id, value) {
    Ok(_) => ()
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_SET,
        "",
        false,
        detail=audit_detail_secret(id, kind, label),
      )
      return Err(api_error(500, "could not store the secret: " + error))
    }
  }
  let row : @repo.SecretRecord = {
    id,
    kind,
    label,
    fingerprint,
    created_at: now,
    updated_at: now,
  }
  match @repo.upsert_secret(home, row) {
    Ok(saved) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_SET,
        "",
        true,
        detail=audit_detail_secret(id, kind, label),
      )
      send_json_value(
        req,
        res,
        201,
        Json::object({ "secret": secret_json(state.config.secrets_dir, saved) }),
      )
      Ok(())
    }
    Err(error) => {
      match @durable.secret_delete(state.config.secrets_dir, id) {
        Ok(_) => ()
        Err(cleanup) =>
          eprintln(
            "limes-console: warning: could not remove the orphan secret file: " +
            cleanup,
          )
      }
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_SET,
        "",
        false,
        detail=audit_detail_secret(id, kind, label),
      )
      Err(api_error(500, "could not store the secret metadata: " + error))
    }
  }
}

///|
async fn handle_secret_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  id : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  if !@durable.is_secret_id(id) {
    @core.record(
      home,
      who.user,
      @core.ACTION_SECRET_DELETE,
      "",
      false,
      detail=audit_detail_secret_id(id),
    )
    return Err(api_error(404, "no secret with id " + rust_quote(id)))
  }
  let existing = match @repo.get_secret(home, id) {
    Ok(Some(row)) => row
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        false,
        detail=audit_detail_secret_id(id),
      )
      return Err(api_error(404, "no secret with id " + rust_quote(id)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        false,
        detail=audit_detail_secret_id(id),
      )
      return Err(api_error(500, "could not read secret: " + error))
    }
  }
  let detail = audit_detail_secret(existing.id, existing.kind, existing.label)
  let refs = match @repo.secret_references(home, id) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        false,
        detail~,
      )
      return Err(api_error(500, "could not read secret references: " + error))
    }
  }
  if refs.length() > 0 {
    @core.record(home, who.user, @core.ACTION_SECRET_DELETE, "", false, detail~)
    return Err(
      api_error(
        409,
        "secret " +
        rust_quote(id) +
        " is still referenced by " +
        refs.join(", ") +
        "; remove or change those credentials first",
      ),
    )
  }
  match @repo.delete_secret(home, id) {
    Ok(true) => {
      match @durable.secret_delete(state.config.secrets_dir, id) {
        Ok(_) => ()
        Err(error) =>
          eprintln(
            "limes-console: warning: could not remove the secret file for " +
            rust_quote(id) +
            ": " +
            error,
          )
      }
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        true,
        detail~,
      )
      send_no_content(req, res)
      Ok(())
    }
    Ok(false) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        false,
        detail~,
      )
      Err(api_error(404, "no secret with id " + rust_quote(id)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SECRET_DELETE,
        "",
        false,
        detail~,
      )
      if error.contains("still referenced") {
        Err(api_error(409, error))
      } else {
        Err(api_error(500, "could not delete the secret: " + error))
      }
    }
  }
}

// --- skills handlers --------------------------------------------------------------------

///|
async fn handle_skills_list(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let _ = who
  let rows = match @repo.list_skills(state.config.home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, "could not read skills: " + error))
  }
  let items : Array[@json.Json] = []
  for row in rows {
    items.push(skill_json(row))
  }
  send_json_value(req, res, 200, Json::object({ "skills": Json::array(items) }))
  Ok(())
}

///|
async fn handle_skills_import(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let fields = match registry_json_object(req, "a skill import") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let raw_url = match registry_opt_string(fields, "url") {
    Ok(Some(value)) => value
    Ok(None) => return Err(api_error(400, "skill import \"url\" is required"))
    Err(error) => return Err(registry_error_text(error))
  }
  let url = match @launcher.validate_git_url(raw_url) {
    Ok(value) => value
    Err(error) => return Err(api_error(400, error))
  }
  let ref : String? = match registry_opt_string(fields, "ref") {
    Ok(None) => None
    Ok(Some(raw)) =>
      match @launcher.validate_git_ref(raw) {
        Ok(value) => value
        Err(error) => return Err(api_error(400, error))
      }
    Err(error) => return Err(registry_error_text(error))
  }
  let name : String? = match registry_opt_string(fields, "name") {
    Ok(None) => None
    Ok(Some(raw)) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        match @launcher.validate_skill_name(trimmed) {
          Ok(_) => Some(trimmed)
          Err(error) => return Err(api_error(400, error))
        }
      }
    }
    Err(error) => return Err(registry_error_text(error))
  }
  let home = state.config.home
  let imported = match @launcher.import_skill_repo(home, url, ref, name) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_IMPORT,
        "",
        false,
        detail=audit_detail_skill_import_failed(url),
      )
      return Err(api_error(400, "could not import skills: " + error))
    }
  }
  let imported_names : Array[String] = []
  let mut commit = ""
  let imported_json : Array[@json.Json] = []
  for result in imported {
    imported_names.push(result.name)
    if commit.length() == 0 {
      commit = result.commit
    }
    match @repo.get_skill(home, result.name) {
      Ok(Some(row)) => imported_json.push(skill_json(row))
      Ok(None) =>
        return Err(
          api_error(
            500,
            "imported skill " + rust_quote(result.name) + " has no database row",
          ),
        )
      Err(error) => return Err(api_error(500, "could not read skill: " + error))
    }
  }
  let rows = match @repo.list_skills(home) {
    Ok(value) => value
    Err(error) => return Err(api_error(500, "could not read skills: " + error))
  }
  let skills_json : Array[@json.Json] = []
  for row in rows {
    skills_json.push(skill_json(row))
  }
  @core.record(
    home,
    who.user,
    @core.ACTION_SKILL_IMPORT,
    "",
    true,
    detail=audit_detail_skill_import(imported_names, commit),
  )
  send_json_value(
    req,
    res,
    201,
    Json::object({
      "imported": Json::array(imported_json),
      "skills": Json::array(skills_json),
    }),
  )
  Ok(())
}

///|
async fn handle_skill_update(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  let fields = match registry_json_object(req, "a skill update") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let enabled = match registry_opt_bool(fields, "enabled") {
    Ok(Some(value)) => value
    Ok(None) =>
      return Err(api_error(400, "skill update \"enabled\" is required"))
    Err(error) => return Err(registry_error_text(error))
  }
  match @repo.get_skill(home, name) {
    Ok(Some(_)) => ()
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_UPDATE,
        "",
        false,
        detail=audit_detail_skill_update(name, enabled),
      )
      return Err(api_error(404, "no skill named " + rust_quote(name)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_UPDATE,
        "",
        false,
        detail=audit_detail_skill_update(name, enabled),
      )
      return Err(api_error(500, "could not read skill: " + error))
    }
  }
  match @launcher.skill_set_enabled(home, name, enabled) {
    Ok(_) => ()
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_UPDATE,
        "",
        false,
        detail=audit_detail_skill_update(name, enabled),
      )
      return Err(api_error(500, "could not update skill: " + error))
    }
  }
  let updated = match @repo.get_skill(home, name) {
    Ok(Some(value)) => value
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_UPDATE,
        "",
        false,
        detail=audit_detail_skill_update(name, enabled),
      )
      return Err(
        api_error(
          500, "the skill disappeared after it was updated; re-read skills",
        ),
      )
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_UPDATE,
        "",
        false,
        detail=audit_detail_skill_update(name, enabled),
      )
      return Err(api_error(500, "could not read skill: " + error))
    }
  }
  @core.record(
    home,
    who.user,
    @core.ACTION_SKILL_UPDATE,
    "",
    true,
    detail=audit_detail_skill_update(name, enabled),
  )
  send_json_value(req, res, 200, Json::object({ "skill": skill_json(updated) }))
  Ok(())
}

///|
/// `DELETE /api/skills/{name}` — remove the skill's directory and DB row atomically (see
/// `launcher::skill_delete`: dirs are staged hidden, the DB row is deleted, and a DB failure
/// restores the dirs; a successful delete removes the staged bytes afterwards).
async fn handle_skill_delete(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  name : String,
) -> Result[Unit, ApiError] {
  let home = state.config.home
  match @repo.get_skill(home, name) {
    Ok(Some(_)) => ()
    Ok(None) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(404, "no skill named " + rust_quote(name)))
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      return Err(api_error(500, "could not read skill: " + error))
    }
  }
  match @launcher.skill_delete(home, name) {
    Ok(_) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_DELETE,
        "",
        true,
        detail=audit_detail_name(name),
      )
      send_no_content(req, res)
      Ok(())
    }
    Err(error) => {
      @core.record(
        home,
        who.user,
        @core.ACTION_SKILL_DELETE,
        "",
        false,
        detail=audit_detail_name(name),
      )
      Err(api_error(500, "could not delete the skill: " + error))
    }
  }
}

// --- toolhost handlers ------------------------------------------------------------------

///|
/// Merge a launcher `ToolhostStatus` with the configured values into a row. `image` falls
/// back to the configured image (the external status carries an empty one) and `url` to the
/// effective URL; `detail` is the launcher's explanation.
fn toolhost_row_from_status(
  state : ServerState,
  status : @launcher.ToolhostStatus,
  now : Int64,
) -> @repo.ToolhostRecord {
  let config = state.config
  let url = if status.url.trim().length() > 0 {
    status.url
  } else {
    config.toolhost_effective_url()
  }
  let image = if status.image.trim().length() > 0 {
    status.image
  } else {
    config.toolhost_image
  }
  {
    mode: status.mode,
    url,
    image,
    status: status.status,
    detail: status.detail,
    updated_at: now,
  }
}

///|
/// The row for an external override (`LIMES_TOOLHOST_URL` set): mode/status `external`; the
/// console manages no container and touches none on start/stop/restart.
fn toolhost_external_row(
  state : ServerState,
  detail : String,
) -> @repo.ToolhostRecord {
  let config = state.config
  let now = @launcher.now_seconds()
  {
    mode: "external",
    url: config.toolhost_url,
    image: config.toolhost_image,
    status: "external",
    detail,
    updated_at: now,
  }
}

///|
/// The failed row for a launcher error, keeping the effective mode/url/image.
fn toolhost_failed_row(
  state : ServerState,
  detail : String,
  now : Int64,
) -> @repo.ToolhostRecord {
  let config = state.config
  {
    mode: if config.toolhost_url.trim().length() > 0 {
      "external"
    } else {
      "managed"
    },
    url: config.toolhost_effective_url(),
    image: config.toolhost_image,
    status: "failed",
    detail,
    updated_at: now,
  }
}

///|
type ToolhostResult = Result[@repo.ToolhostRecord, String]

///|
fn toolhost_row_is_same(
  left : @repo.ToolhostRecord,
  right : @repo.ToolhostRecord,
) -> Bool {
  left.mode == right.mode &&
  left.url == right.url &&
  left.image == right.image &&
  left.status == right.status &&
  left.detail == right.detail
}

///|
/// Persist a toolhost row when it differs from the stored one. Returns the stored row
/// (with its existing `updated_at` when nothing changed).
fn persist_toolhost_row(
  state : ServerState,
  row : @repo.ToolhostRecord,
) -> ToolhostResult {
  match @repo.get_toolhost(state.config.home) {
    Ok(Some(existing)) =>
      if toolhost_row_is_same(existing, row) {
        Ok(existing)
      } else {
        @repo.save_toolhost(state.config.home, row)
      }
    Ok(None) => @repo.save_toolhost(state.config.home, row)
    Err(error) => Err(error)
  }
}

///|
/// Fresh toolhost state: ask the launcher for the live status, persist a changed row, and
/// return it. A launcher error becomes a `failed` row with the detail.
async fn toolhost_refresh(
  state : ServerState,
) -> Result[@repo.ToolhostRecord, ApiError] {
  let now = @launcher.now_seconds()
  let row = if state.config.toolhost_url.trim().length() > 0 {
    toolhost_external_row(
      state, "LIMES_TOOLHOST_URL is set; the console uses the external toolhost and manages no container",
    )
  } else {
    let settings = launcher_settings_from(state.config)
    match @launcher.toolhost_status(settings) {
      Ok(status) => toolhost_row_from_status(state, status, now)
      Err(error) => toolhost_failed_row(state, error, now)
    }
  }
  match persist_toolhost_row(state, row) {
    Ok(stored) => Ok(stored)
    Err(error) =>
      Err(api_error(500, "could not store the toolhost state: " + error))
  }
}

///|
async fn handle_toolhost_get(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
) -> Result[Unit, ApiError] {
  let _ = who
  let before = match @repo.get_toolhost(state.config.home) {
    Ok(value) => value
    Err(error) =>
      return Err(api_error(500, "could not read the toolhost state: " + error))
  }
  let row = match toolhost_refresh(state) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let changed = match before {
    Some(existing) => !toolhost_row_is_same(existing, row)
    None => true
  }
  if changed {
    refresh_mcp_registry(state)
  }
  send_json_value(req, res, 200, toolhost_json(row))
  Ok(())
}

///|
/// `start`, `stop` or `restart`: run the launcher lifecycle, persist the resulting status,
/// refresh the MCP catalog (managed tools become served/unserved), audit, and return the
/// status object directly. A soft failure (missing image, no managed launcher) is a 200
/// with `status: failed|unsupported` and `ok=false` in the audit row.
async fn handle_toolhost_action(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  action : String,
) -> Result[Unit, ApiError] {
  let config = state.config
  let now = @launcher.now_seconds()
  let audit_action = match action {
    "start" => @core.ACTION_TOOLHOST_START
    "stop" => @core.ACTION_TOOLHOST_STOP
    _ => @core.ACTION_TOOLHOST_RESTART
  }
  let row = if config.toolhost_url.trim().length() > 0 {
    toolhost_external_row(
      state, "LIMES_TOOLHOST_URL is set; the console uses the external toolhost and manages no container",
    )
  } else {
    let settings = launcher_settings_from(config)
    let outcome : Result[@launcher.ToolhostStatus, String] = match action {
      "start" =>
        @launcher.toolhost_start(
          settings,
          config.home,
          config.toolhost_image,
          None,
        )
      "stop" => @launcher.toolhost_stop(settings)
      _ =>
        @launcher.toolhost_restart(
          settings,
          config.home,
          config.toolhost_image,
          None,
        )
    }
    match outcome {
      Ok(status) => toolhost_row_from_status(state, status, now)
      Err(error) => toolhost_failed_row(state, error, now)
    }
  }
  let stored = match persist_toolhost_row(state, row) {
    Ok(value) => value
    Err(error) => {
      @core.record(
        config.home,
        who.user,
        audit_action,
        "",
        false,
        detail=audit_detail_toolhost(action, row.mode, row.status),
      )
      return Err(api_error(500, "could not store the toolhost state: " + error))
    }
  }
  refresh_mcp_registry(state)
  let ok = stored.status == "running" ||
    stored.status == "stopped" ||
    stored.status == "external"
  @core.record(
    config.home,
    who.user,
    audit_action,
    "",
    ok,
    detail=audit_detail_toolhost(action, stored.mode, stored.status),
  )
  send_json_value(req, res, 200, toolhost_json(stored))
  Ok(())
}

// --- registry dispatch ------------------------------------------------------------------

///|
/// Dispatch one registry route after auth, method and path decoding. `id` is the decoded
/// path parameter (empty for collection routes); the handlers validate it where needed.
async fn handle_registry_route(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
  who : @core.Identity,
  kind : RouteKind,
  id : String,
) -> Result[Unit, ApiError] {
  match kind {
    Providers =>
      if req.meth is @http.Post {
        handle_provider_create(state, req, res, who)
      } else {
        handle_providers_list(state, req, res, who)
      }
    ProviderDetail =>
      if req.meth is @http.Delete {
        handle_provider_delete(state, req, res, who, id)
      } else {
        handle_provider_update(state, req, res, who, id)
      }
    ProviderDefault => handle_provider_default(state, req, res, who, id)
    SessionProvider => handle_session_provider(state, req, res, who, id)
    McpServers =>
      if req.meth is @http.Post {
        handle_mcp_server_create(state, req, res, who)
      } else {
        handle_mcp_servers_list(state, req, res, who)
      }
    McpServerDetail =>
      if req.meth is @http.Delete {
        handle_mcp_server_delete(state, req, res, who, id)
      } else {
        handle_mcp_server_update(state, req, res, who, id)
      }
    McpServerDiscover => handle_mcp_server_discover(state, req, res, who, id)
    Secrets =>
      if req.meth is @http.Post {
        handle_secret_create(state, req, res, who)
      } else {
        handle_secrets_list(state, req, res, who)
      }
    SecretDetail => handle_secret_delete(state, req, res, who, id)
    Skills => handle_skills_list(state, req, res, who)
    SkillImport =>
      if req.meth is @http.Post {
        handle_skills_import(state, req, res, who)
      } else if req.meth is @http.Put {
        handle_skill_update(state, req, res, who, "import")
      } else {
        handle_skill_delete(state, req, res, who, "import")
      }
    SkillDetail =>
      if req.meth is @http.Put {
        handle_skill_update(state, req, res, who, id)
      } else {
        handle_skill_delete(state, req, res, who, id)
      }
    Toolhost => handle_toolhost_get(state, req, res, who)
    ToolhostStart => handle_toolhost_action(state, req, res, who, "start")
    ToolhostStop => handle_toolhost_action(state, req, res, who, "stop")
    ToolhostRestart => handle_toolhost_action(state, req, res, who, "restart")
    _ => Err(api_error(404, "no such endpoint"))
  }
}

///|
/// Whether a route is one of the registry routes (handled by `handle_registry_route`).
fn route_is_registry(kind : RouteKind) -> Bool {
  match kind {
    Providers
    | ProviderDetail
    | ProviderDefault
    | SessionProvider
    | McpServers
    | McpServerDetail
    | McpServerDiscover
    | Secrets
    | SecretDetail
    | Skills
    | SkillImport
    | SkillDetail
    | Toolhost
    | ToolhostStart
    | ToolhostStop
    | ToolhostRestart => true
    _ => false
  }
}
