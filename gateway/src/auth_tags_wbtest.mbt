// Gateway auth and tag tests: the two provider auth styles and body tag injection.
// Whitebox: same package as main.mbt, so the private helpers are visible. `moon test`
// (native) runs them; the release build does not include `*_wbtest.mbt`.

///|
test "auth: OpenAI POST gets a bearer token and a content-type" {
  let cfg : Cfg = {
    key: "sk-test",
    base: "https://api.openai.com",
    style: "openai",
    tags: [],
    version: "2023-06-01",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  let headers = auth_headers(cfg, true)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("authorization")).unwrap_or(""),
    "Bearer sk-test",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "application/json",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("x-api-key")).unwrap_or(""),
    "",
  )
}

///|
test "auth: OpenAI GET carries the token but no content-type" {
  let cfg : Cfg = {
    key: "sk-test",
    base: "https://api.openai.com",
    style: "openai",
    tags: [],
    version: "2023-06-01",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  let headers = auth_headers(cfg, false)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("Authorization")).unwrap_or(""),
    "Bearer sk-test",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "",
  )
}

///|
test "auth: Anthropic uses x-api-key and anthropic-version, never a bearer token" {
  let cfg : Cfg = {
    key: "sk-ant",
    base: "https://api.anthropic.com",
    style: "anthropic",
    tags: [],
    version: "2024-06-01",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  let headers = auth_headers(cfg, true)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("x-api-key")).unwrap_or(""),
    "sk-ant",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("anthropic-version")).unwrap_or(""),
    "2024-06-01",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("authorization")).unwrap_or(""),
    "",
  )
}

///|
test "tags: an OpenAI body gets the configured tags array" {
  let cfg : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: ["limes", "sess-7"],
    version: "v",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  let out = with_tags(cfg, "{\"model\":\"gpt-4o\"}")
  match @json.parse(out) {
    @json.Json::Object(m) => {
      @debug.assert_eq(json_str(m, "model").unwrap_or(""), "gpt-4o")
      match m.get("tags") {
        Some(@json.Json::Array(tags)) => {
          @debug.assert_eq(tags.length(), 2)
          @debug.assert_eq(
            json_str({ "t": tags[0] }, "t").unwrap_or(""),
            "limes",
          )
          @debug.assert_eq(
            json_str({ "t": tags[1] }, "t").unwrap_or(""),
            "sess-7",
          )
        }
        _ => fail("expected a tags array")
      }
    }
    _ => fail("the body is no longer a JSON object")
  }
}

///|
test "tags: a body that already carries tags is forwarded verbatim" {
  let cfg : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: ["limes"],
    version: "v",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  let body = "{\"model\":\"m\",\"tags\":[\"mine\"]}"
  @debug.assert_eq(with_tags(cfg, body), body)
}

///|
test "tags: Anthropic bodies, untagged configs and non-object bodies are untouched" {
  let anthropic : Cfg = {
    key: "k",
    base: "b",
    style: "anthropic",
    tags: ["limes"],
    version: "v",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  @debug.assert_eq(
    with_tags(anthropic, "{\"model\":\"m\"}"),
    "{\"model\":\"m\"}",
  )
  let untagged : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: [],
    version: "v",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  @debug.assert_eq(
    with_tags(untagged, "{\"model\":\"m\"}"),
    "{\"model\":\"m\"}",
  )
  // never guess: invalid JSON and JSON that is not an object go through as sent.
  @debug.assert_eq(with_tags(untagged, "{not json"), "{not json")
  let tagged : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: ["limes"],
    version: "v",
    audit: "",
    audit_strict: false,
    owner: "",
    redact: false,
    redact_pii: false,
    console_url: "",
    console_token: "",
    session_id: "",
    session_token: "",
    provider_lease: false,
    provider_name: "",
  }
  @debug.assert_eq(with_tags(tagged, "[1,2,3]"), "[1,2,3]")
}
