//! Provider lease: when the console owns LLM provider management, a session gateway asks it
//! for one provider on each model call and injects that credential into the upstream request.
//!
//! The gateway stores no long-lived provider key. The console's internal service token only
//! authorizes this read-only lease request; a missing console, a refused session, or an empty
//! lease fails closed with 503, never a fallback to an environment key.

///|
struct ProviderLease {
  base_url : String
  style : String
  key : String
  tags : Array[String]
  version : String?
}

///|
fn provider_lease_json(text : String) -> Result[ProviderLease, String] {
  let parsed = @json.parse(text) catch {
    _ => return Err("console returned non-JSON for the provider lease")
  }
  let object = match parsed {
    @json.Json::Object(m) => m
    _ => return Err("console returned a non-object provider lease")
  }
  let base_url = match object.get("base_url") {
    Some(@json.Json::String(value)) if value.trim().length() > 0 =>
      value.trim().to_owned()
    _ => return Err("the provider lease has no non-empty base_url")
  }
  let style = match object.get("style") {
    Some(@json.Json::String(value)) if value.trim().length() > 0 =>
      value.trim().to_owned()
    _ => "openai"
  }
  let key = match object.get("api_key") {
    Some(@json.Json::String(value)) => value
    _ => return Err("the provider lease has no api_key")
  }
  if key.length() == 0 {
    return Err("the provider lease carries an empty api_key")
  }
  let tags : Array[String] = []
  match object.get("api_tags") {
    Some(@json.Json::Array(items)) =>
      for item in items {
        match item {
          @json.Json::String(value) if value.length() > 0 => tags.push(value)
          _ => ()
        }
      }
    _ => ()
  }
  let version = match object.get("anthropic_version") {
    Some(@json.Json::String(value)) if value.trim().length() > 0 =>
      Some(value.trim().to_owned())
    _ => None
  }
  Ok({ base_url, style, key, tags, version, })
}

///|
/// The provider one model call uses. With provider leasing off this is the legacy
/// environment-configured gateway; with it on the console is authoritative and there is no
/// fallback to the legacy fields.
async fn provider_for_call(cfg : Cfg) -> Result[ProviderLease, String] {
  if !cfg.provider_lease {
    return Ok({
      base_url: cfg.base,
      style: cfg.style,
      key: cfg.key,
      tags: cfg.tags,
      version: Some(cfg.version),
    })
  }
  if cfg.console_url.trim().length() == 0 {
    return Err(
      "provider leasing is enabled but LIMES_CONSOLE_INTERNAL_URL is not set",
    )
  }
  let base = cfg.console_url.trim().to_owned()
  let endpoint = if base.has_suffix("/") {
    base[:base.length() - 1].to_owned() + "/internal/provider/lease"
  } else {
    base + "/internal/provider/lease"
  }
  let fields : Map[String, @json.Json] = Map([])
  fields["session_id"] = @json.Json::string(cfg.session_id)
  if cfg.provider_name.trim().length() > 0 {
    fields["provider"] = @json.Json::string(cfg.provider_name.trim().to_owned())
  }
  let body = @json.Json::object(fields).stringify()
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers["content-type"] = "application/json"
  headers["accept"] = "application/json"
  if cfg.console_token.length() > 0 {
    headers["authorization"] = "Bearer \{cfg.console_token}"
  }
  let result = @http.post_text(endpoint, body, headers~) catch {
    _ =>
      return Err(
        "the console provider lease is unreachable; the model call was not sent",
      )
  }
  let (head, msg) = result
  let text = @utf8.decode_lossy(msg.binary())
  if head.code < 200 || head.code >= 300 {
    let detail = mcp_error_message(text, head.code)
    return Err("the console refused the provider lease: \{detail}")
  }
  provider_lease_json(text)
}
