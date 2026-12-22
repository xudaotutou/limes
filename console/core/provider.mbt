//! LLM provider control plane for the single-person console (ADR 0035).
//!
//! The console is the source of truth for which model endpoint a session may use and for
//! that provider's credential. Providers live in `console.db` (schema v5): metadata,
//! per-session overrides and a `credential_ref` naming a secret; the secret value itself
//! lives only in `<secrets_dir>/<credential_ref>`. A session gateway leases one provider by
//! session id; the lease is the only place the plaintext key leaves the console, and it
//! never appears in an agent environment, session record, catalog, audit row or log.
//!
//! `from_rows` builds the control from database rows (and `from_db` reads them from the
//! console store); only enabled providers are selectable. There is no file registry and no
//! single-provider fallback: a provider is configured through the console API.

///|
pub(all) struct LlmProvider {
  name : String
  base_url : String
  style : String
  /// The secret id (`sec_<24hex>`) under `secrets_dir`, or `None` when no credential is
  /// configured.
  credential_ref : String?
  api_tags : Array[String]
  anthropic_version : String?
}

///|
pub(all) struct ProviderLease {
  name : String
  base_url : String
  style : String
  api_key : String
  api_tags : Array[String]
  anthropic_version : String?
}

///|
pub(all) struct ProviderControl {
  enabled : Bool
  providers : Array[LlmProvider]
  default : String?
  /// session id -> provider name. An absent session uses `default` (or the only enabled
  /// provider).
  sessions : Map[String, String]
  secrets_dir : String
}

///|
fn provider_resolved_style(style : String, base_url : String) -> String {
  match style.to_lower() {
    "anthropic" => "anthropic"
    "auto" =>
      if base_url.contains("anthropic") {
        "anthropic"
      } else {
        "openai"
      }
    _ => "openai"
  }
}

///|
pub fn ProviderControl::disabled() -> ProviderControl {
  {
    enabled: false,
    providers: [],
    default: None,
    sessions: Map([]),
    secrets_dir: "",
  }
}

///|
fn provider_parse_api_tags(
  name : String,
  api_tags_json : String,
) -> Result[Array[String], String] {
  let parsed = @json.parse(api_tags_json) catch {
    _ =>
      return Err(
        "provider '\{name}' has an unreadable api_tags_json in console.db",
      )
  }
  match parsed {
    @json.Json::Array(items) => {
      let tags : Array[String] = []
      for item in items {
        match item {
          @json.Json::String(value) => tags.push(value)
          _ =>
            return Err(
              "provider '\{name}' has a non-string api_tags entry in console.db",
            )
        }
      }
      Ok(tags)
    }
    _ => Err("provider '\{name}' has a non-array api_tags_json in console.db")
  }
}

///|
/// Build the lease/policy control from database rows. Only `enabled` rows are selectable;
/// the default is the row flagged `is_default` when it is enabled, otherwise the first
/// enabled row (`created_at ASC, name ASC` as stored). Session overrides that name a
/// disabled/unknown provider are dropped so the session follows the default. A row with no
/// `credential_ref` is still listed (the lease fails clearly if selected).
pub fn ProviderControl::from_rows(
  rows : Array[@db.ProviderRow],
  sessions : Map[String, String],
  secrets_dir : String,
) -> Result[ProviderControl, String] {
  let providers : Array[LlmProvider] = []
  let enabled : Map[String, Bool] = Map([])
  let mut flagged_default : String? = None
  let mut first_enabled : String? = None
  for row in rows {
    if !row.enabled {
      continue
    }
    let tags = match provider_parse_api_tags(row.name, row.api_tags_json) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    providers.push({
      name: row.name,
      base_url: row.base_url,
      style: row.style,
      credential_ref: row.credential_ref,
      api_tags: tags,
      anthropic_version: row.anthropic_version,
    })
    enabled[row.name] = true
    if first_enabled is None {
      first_enabled = Some(row.name)
    }
    if row.is_default {
      flagged_default = Some(row.name)
    }
  }
  let default = match flagged_default {
    Some(_) => flagged_default
    None => first_enabled
  }
  let filtered : Map[String, String] = Map([])
  for session, provider in sessions {
    match enabled.get(provider) {
      Some(true) => filtered[session] = provider
      _ => ()
    }
  }
  Ok({
    enabled: providers.length() > 0,
    providers,
    default,
    sessions: filtered,
    secrets_dir,
  })
}

///|
/// Read the provider registry from `<home>/console.db` and build the control.
pub fn ProviderControl::from_db(
  home : String,
  secrets_dir : String,
) -> Result[ProviderControl, String] {
  let rows = match @db.list_providers(home) {
    Ok(value) => value
    Err(error) => return Err("cannot read providers from console.db: " + error)
  }
  let pairs = match @db.list_provider_sessions(home) {
    Ok(value) => value
    Err(error) =>
      return Err(
        "cannot read the session provider overrides from console.db: " + error,
      )
  }
  let sessions : Map[String, String] = Map([])
  for pair in pairs {
    sessions[pair.0] = pair.1
  }
  ProviderControl::from_rows(rows, sessions, secrets_dir)
}

///|
fn ProviderControl::provider_named(
  self : ProviderControl,
  name : String,
) -> LlmProvider? {
  for provider in self.providers {
    if provider.name == name {
      return Some(provider)
    }
  }
  None
}

///|
fn ProviderControl::provider_choose(
  self : ProviderControl,
  session_id : String,
  requested : String?,
) -> Result[LlmProvider, String] {
  match requested {
    Some(name) if name.trim().length() > 0 => {
      let wanted = name.trim().to_owned()
      match self.provider_named(wanted) {
        Some(provider) => return Ok(provider)
        None => return Err("provider '\{wanted}' is not configured")
      }
    }
    _ => ()
  }
  match self.sessions.get(session_id) {
    Some(name) =>
      match self.provider_named(name) {
        Some(provider) => return Ok(provider)
        None => ()
      }
    None => ()
  }
  match self.default {
    Some(name) =>
      match self.provider_named(name) {
        Some(provider) => return Ok(provider)
        None => return Err("default provider '\{name}' is not configured")
      }
    None =>
      if self.providers.length() > 0 {
        return Ok(self.providers[0])
      } else {
        return Err("no LLM provider is configured")
      }
  }
}

///|
fn provider_credential_path(
  secrets_dir : String,
  credential_ref : String,
) -> String {
  if secrets_dir.length() == 0 {
    ""
  } else if secrets_dir.has_suffix("/") {
    secrets_dir + credential_ref
  } else {
    secrets_dir + "/" + credential_ref
  }
}

///|
/// Lease one provider for a session. The console is the only process that reads the
/// credential file; the gateway receives a short-lived plaintext value and holds it only in
/// memory. A missing, empty or unreferenced secret is an error, never a fallback to an
/// environment key.
pub fn ProviderControl::lease(
  self : ProviderControl,
  session_id : String,
  requested : String?,
) -> Result[ProviderLease, String] {
  if !self.enabled {
    return Err("no LLM provider is configured on this console")
  }
  let provider = match self.provider_choose(session_id, requested) {
    Ok(provider) => provider
    Err(error) => return Err(error)
  }
  let credential_ref = match provider.credential_ref {
    Some(value) if value.trim().length() > 0 => value
    _ =>
      return Err(
        "provider '\{provider.name}' has no credential configured; set one through the console",
      )
  }
  let path = provider_credential_path(self.secrets_dir, credential_ref)
  if path.length() == 0 {
    return Err(
      "provider '\{provider.name}' needs a credential but no secrets directory is configured",
    )
  }
  let text = @fs.read_file_to_string(path) catch {
    @fs.IOError(message) =>
      return Err(
        "cannot read the credential for provider '\{provider.name}': \{message}",
      )
  }
  let key = text.trim().to_owned()
  if key.length() == 0 {
    return Err("the credential for provider '\{provider.name}' is empty")
  }
  Ok({
    name: provider.name,
    base_url: provider.base_url,
    style: provider_resolved_style(provider.style, provider.base_url),
    api_key: key,
    api_tags: provider.api_tags,
    anthropic_version: provider.anthropic_version,
  })
}
