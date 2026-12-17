//! LLM provider control plane for the single-operator console.
//!
//! The console is the source of truth for which model endpoint a session may use and for
//! that provider's credential. A session gateway leases one provider by session id; the
//! lease is the only place the plaintext key leaves the console, and it never appears in an
//! agent environment, session record or log.
//!
//! Two configuration forms are accepted:
//!
//! - an explicit registry file (`LIMES_PROVIDER_CONFIG_FILE`) with named providers, a default,
//!   and optional per-session provider selection;
//! - the existing single-provider setup (`LIMES_PROVIDER_KEY_FILE` + launcher `api_base` /
//!   `api_style`), which is promoted into one provider named `default`.
//!
//! The second form is compatibility, not a second authority: the file is read here, and the
//! gateway receives a lease rather than the file path or its contents.

///|
pub(all) struct LlmProvider {
  name : String
  base_url : String
  style : String
  /// Absolute path, or a file name under `secrets_dir`.
  credential : String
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
  /// session id -> provider name. An absent session uses `default` (or the only provider).
  sessions : Map[String, String]
  secrets_dir : String
}

///|
fn provider_json_object(obj : @json.Json) -> Map[String, @json.Json]? {
  match obj {
    @json.Json::Object(map) => Some(map)
    _ => None
  }
}

///|
fn provider_json_string(obj : Map[String, @json.Json], key : String) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn provider_json_strings(
  obj : Map[String, @json.Json],
  key : String,
) -> Array[String] {
  let out : Array[String] = []
  match obj.get(key) {
    Some(@json.Json::Array(items)) =>
      for item in items {
        match item {
          @json.Json::String(value) => out.push(value)
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
fn provider_parse(value : @json.Json) -> Result[LlmProvider, String] {
  let obj = match provider_json_object(value) {
    Some(obj) => obj
    None => return Err("a provider entry is not a JSON object")
  }
  let name = match provider_json_string(obj, "name") {
    Some(name) if name.trim().length() > 0 => name.trim().to_owned()
    _ => return Err("a provider entry has no non-empty name")
  }
  let base_url = match provider_json_string(obj, "base_url") {
    Some(url) if url.trim().length() > 0 => url.trim().to_owned()
    _ =>
      match provider_json_string(obj, "url") {
        Some(url) if url.trim().length() > 0 => url.trim().to_owned()
        _ => return Err("provider '\{name}' has no non-empty base_url")
      }
  }
  let style = provider_json_string(obj, "style")
    .unwrap_or("openai")
    .trim()
    .to_owned()
  let credential = provider_json_string(obj, "credential")
    .unwrap_or(name)
    .trim()
    .to_owned()
  Ok({
    name,
    base_url,
    style,
    credential,
    api_tags: provider_json_strings(obj, "api_tags"),
    anthropic_version: match provider_json_string(obj, "anthropic_version") {
      Some(value) if value.trim().length() > 0 => Some(value.trim().to_owned())
      _ => None
    },
  })
}

///|
fn provider_parse_sessions(
  obj : Map[String, @json.Json],
) -> Map[String, String] {
  let sessions : Map[String, String] = Map([])
  match obj.get("sessions") {
    Some(@json.Json::Object(m)) =>
      for session, value in m {
        match value {
          @json.Json::String(provider) if provider.trim().length() > 0 =>
            sessions[session] = provider.trim().to_owned()
          _ => ()
        }
      }
    _ => ()
  }
  sessions
}

///|
fn provider_default_base(style : String) -> String {
  if style == "anthropic" {
    "https://api.anthropic.com/v1"
  } else {
    "https://api.openai.com/v1"
  }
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
/// Load the provider registry, or promote the existing single-provider configuration into
/// one provider named `default`. A malformed explicit registry is an error: silently running
/// with no provider would turn a deployment mistake into a late 503.
pub fn ProviderControl::load(
  config_file : String,
  secrets_dir : String,
  provider_key_file : String?,
  api_base : String?,
  api_style : String?,
) -> Result[ProviderControl, String] {
  if config_file.trim().length() > 0 {
    let text = @fs.read_file_to_string(config_file) catch {
      @fs.IOError(message) =>
        return Err("cannot read provider registry \{config_file}: \{message}")
    }
    let parsed = @json.parse(text) catch {
      _ => return Err("provider registry \{config_file} is not valid JSON")
    }
    let obj = match provider_json_object(parsed) {
      Some(obj) => obj
      None =>
        return Err("provider registry \{config_file} must be a JSON object")
    }
    let providers : Array[LlmProvider] = []
    match obj.get("providers") {
      Some(@json.Json::Array(items)) =>
        for item in items {
          match provider_parse(item) {
            Ok(provider) => providers.push(provider)
            Err(error) => return Err(error)
          }
        }
      _ => ()
    }
    if providers.length() == 0 {
      return Err("provider registry \{config_file} has no providers")
    }
    let default = match provider_json_string(obj, "default") {
      Some(name) if name.trim().length() > 0 => Some(name.trim().to_owned())
      _ => None
    }
    match default {
      Some(name) =>
        if !providers.any(fn(provider) { provider.name == name }) {
          return Err(
            "provider registry default '\{name}' is not one of its providers",
          )
        }
      None => ()
    }
    return Ok({
      enabled: true,
      providers,
      default,
      sessions: provider_parse_sessions(obj),
      secrets_dir,
    })
  }
  match provider_key_file {
    Some(path) if path.trim().length() > 0 => {
      let base = api_base.unwrap_or(
        provider_default_base(api_style.unwrap_or("openai")),
      )
      let style = provider_resolved_style(api_style.unwrap_or("openai"), base)
      Ok({
        enabled: true,
        providers: [
          {
            name: "default",
            base_url: base,
            style,
            credential: path.trim().to_owned(),
            api_tags: [],
            anthropic_version: None,
          },
        ],
        default: Some("default"),
        sessions: Map([]),
        secrets_dir,
      })
    }
    _ =>
      Ok({
        enabled: false,
        providers: [],
        default: None,
        sessions: Map([]),
        secrets_dir,
      })
  }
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
        None => return Err("session provider '\{name}' is not configured")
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
  credential : String,
) -> String {
  if credential.has_prefix("/") {
    credential
  } else if secrets_dir.length() == 0 {
    ""
  } else if secrets_dir.has_suffix("/") {
    secrets_dir + credential
  } else {
    secrets_dir + "/" + credential
  }
}

///|
/// Lease one provider for a session. The console is the only process that reads the
/// credential file; the gateway receives a short-lived plaintext value and holds it only in
/// memory. A missing or empty secret is an error, never a fallback to an environment key.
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
  let path = provider_credential_path(self.secrets_dir, provider.credential)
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
