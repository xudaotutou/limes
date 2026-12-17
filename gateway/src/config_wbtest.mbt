// Gateway config tests: environment parsing, defaults, base/URL trimming, tags.
// Whitebox: same package as main.mbt, so the private helpers are visible. `moon test`
// (native) runs them; the release build does not include `*_wbtest.mbt`.

///|
/// ---------------------------------------------------------------------------------------
/// Tests. Pure functions only: no socket is bound, no file is written, no environment is read
/// and `main` above is not run by `moon test` (the generated test entry replaces it). They
/// live in this file rather than in a `*_wbtest.mbt` companion for now: the gateway is one
/// package and the tests were moved with the source; splitting them out is a follow-up.
/// Run: `cd gateway && moon test` (the module's `preferred_target` is native).
/// ---------------------------------------------------------------------------------------
test "config: OpenAI defaults" {
  let env : Map[String, String] = Map([])
  let cfg = match config_from_env(env, Some("sk-test")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.key, "sk-test")
  @debug.assert_eq(cfg.style, "openai")
  @debug.assert_eq(cfg.base, "https://api.openai.com")
  @debug.assert_eq(cfg.version, "2023-06-01")
  @debug.assert_eq(cfg.audit, "/audit/usage.jsonl")
  @debug.assert_eq(cfg.audit_strict, false)
  @debug.assert_eq(cfg.owner, "")
  @debug.assert_eq(cfg.tags.length(), 0)
}

///|
test "config: anthropic defaults, and an explicit base still wins" {
  let env : Map[String, String] = Map([])
  env["LIMES_API_STYLE"] = "anthropic"
  let cfg = match config_from_env(env, Some("sk-ant")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.style, "anthropic")
  @debug.assert_eq(cfg.base, "https://api.anthropic.com")
  let env2 : Map[String, String] = Map([])
  env2["LIMES_API_STYLE"] = "anthropic"
  env2["LIMES_API_BASE"] = "https://proxy.example/v1"
  let cfg2 = match config_from_env(env2, Some("sk-ant")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg2.base, "https://proxy.example")
}

///|
test "config: the base loses a trailing slash and a /v1 suffix" {
  let cases : Array[(String, String)] = [
    ("https://api.example/v1", "https://api.example"),
    ("https://api.example/", "https://api.example"),
    ("https://api.example/v1/", "https://api.example"),
    ("https://api.example", "https://api.example"),
    ("http://127.0.0.1:8080/v1", "http://127.0.0.1:8080"),
  ]
  for c in cases {
    let env : Map[String, String] = Map([])
    env["LIMES_API_BASE"] = c.0
    let cfg = match config_from_env(env, Some("k")) {
      Ok(cfg) => cfg
      Err(e) => fail(e)
    }
    @debug.assert_eq(cfg.base, c.1)
  }
  @debug.assert_eq(strip_v1("x/v1/"), "x")
}

///|
test "config: tags are split, trimmed and empty ones dropped" {
  let env : Map[String, String] = Map([])
  env["LIMES_API_TAGS"] = " limes , team ,, "
  let cfg = match config_from_env(env, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.tags.length(), 2)
  @debug.assert_eq(cfg.tags[0], "limes")
  @debug.assert_eq(cfg.tags[1], "team")
}

///|
test "config: version, audit, strict and owner are parsed as documented" {
  let env : Map[String, String] = Map([])
  env["LIMES_ANTHROPIC_VERSION"] = "2024-06-01"
  env["LIMES_AUDIT_FILE"] = "/tmp/usage.jsonl"
  env["LIMES_AUDIT_STRICT"] = "1"
  env["LIMES_LEDGER_OWNER"] = "alice"
  let cfg = match config_from_env(env, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.version, "2024-06-01")
  @debug.assert_eq(cfg.audit, "/tmp/usage.jsonl")
  @debug.assert_eq(cfg.audit_strict, true)
  @debug.assert_eq(cfg.owner, "alice")
  // Blank values are absent: the version falls back, an empty ledger path means "no ledger",
  // and a blank owner is omitted from the lines rather than written as "".
  let env2 : Map[String, String] = Map([])
  env2["LIMES_ANTHROPIC_VERSION"] = "   "
  env2["LIMES_AUDIT_FILE"] = "  "
  env2["LIMES_AUDIT_STRICT"] = "true"
  env2["LIMES_LEDGER_OWNER"] = "   "
  let cfg2 = match config_from_env(env2, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg2.version, "2023-06-01")
  @debug.assert_eq(cfg2.audit, "")
  @debug.assert_eq(cfg2.audit_strict, true)
  @debug.assert_eq(cfg2.owner, "")
  let env3 : Map[String, String] = Map([])
  env3["LIMES_AUDIT_STRICT"] = "yes"
  let cfg3 = match config_from_env(env3, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg3.audit_strict, true)
}

///|
test "config: an unknown style is OpenAI, not anthropic" {
  let env : Map[String, String] = Map([])
  env["LIMES_API_STYLE"] = "Anthropic"
  let cfg = match config_from_env(env, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.style, "openai")
  @debug.assert_eq(cfg.base, "https://api.openai.com")
}

///|
test "config: a missing or empty credential is an error, unless the console leases it" {
  let env : Map[String, String] = Map([])
  match config_from_env(env, None) {
    Ok(_) => fail("expected an error without a credential")
    Err(e) => @debug.assert_eq(e.contains("no credential"), true)
  }
  match config_from_env(env, Some("")) {
    Ok(_) => fail("expected an error for an empty credential")
    Err(e) => @debug.assert_eq(e, "the credential is empty")
  }
  // Console-owned provider management: the gateway starts keyless and asks the console for
  // one provider lease per model call. No environment key is needed or accepted as fallback.
  let leased : Map[String, String] = Map([])
  leased["LIMES_PROVIDER_LEASE"] = "1"
  leased["LIMES_CONSOLE_INTERNAL_URL"] = "http://console.internal:18991"
  leased["LIMES_CONSOLE_INTERNAL_TOKEN"] = "service-token"
  leased["LIMES_SESSION_ID"] = "s-1"
  let cfg = match config_from_env(leased, None) {
    Ok(cfg) => cfg
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.provider_lease, true)
  @debug.assert_eq(cfg.key, "")
  @debug.assert_eq(cfg.session_id, "s-1")
  // A lease flag without the console endpoint is a startup error, not a silent fallback.
  let incomplete : Map[String, String] = Map([])
  incomplete["LIMES_PROVIDER_LEASE"] = "1"
  match config_from_env(incomplete, None) {
    Ok(_) => fail("expected a lease configuration error")
    Err(e) => @debug.assert_eq(e.contains("LIMES_CONSOLE_INTERNAL_URL"), true)
  }
}

///|
test "config: auto infers the wire style from the base" {
  let anthropic : Map[String, String] = Map([])
  anthropic["LIMES_API_STYLE"] = "auto"
  anthropic["LIMES_API_BASE"] = "https://proxy.example/anthropic/v1"
  let cfg = match config_from_env(anthropic, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.style, "anthropic")
  @debug.assert_eq(cfg.base, "https://proxy.example/anthropic")

  let openai : Map[String, String] = Map([])
  openai["LIMES_API_STYLE"] = "auto"
  openai["LIMES_API_BASE"] = "http://magpie.example:3425/v1"
  let cfg2 = match config_from_env(openai, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg2.style, "openai")
  @debug.assert_eq(cfg2.base, "http://magpie.example:3425")
}

///|
test "config: request redaction is off by default and parsed case-insensitively" {
  let env : Map[String, String] = Map([])
  let cfg = match config_from_env(env, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg.redact, false)
  @debug.assert_eq(cfg.redact_pii, false)

  let on : Map[String, String] = Map([])
  on["LIMES_GATEWAY_REDACT"] = "YES"
  on["LIMES_GATEWAY_REDACT_PII"] = "true"
  let cfg2 = match config_from_env(on, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg2.redact, true)
  @debug.assert_eq(cfg2.redact_pii, true)

  let off : Map[String, String] = Map([])
  off["LIMES_GATEWAY_REDACT"] = "0"
  off["LIMES_GATEWAY_REDACT_PII"] = "  "
  let cfg3 = match config_from_env(off, Some("k")) {
    Ok(c) => c
    Err(e) => fail(e)
  }
  @debug.assert_eq(cfg3.redact, false)
  @debug.assert_eq(cfg3.redact_pii, false)
}
