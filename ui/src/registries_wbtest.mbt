///|
/// White-box tests for the ADR 0035 person-managed registry helpers in `registries.mbt`:
/// the tolerant response parsers, the labels/copy helpers, the write-only credential request
/// bodies, the MCP tools-JSON client validation, the skills import/commit text and the
/// toolhost can/cannot/result decisions.
///
/// White-box because these are package-private, and pure: no `@js`, no DOM, no `fetch`, so the
/// suite runs offline. The views, actions and wire shapes are covered end-to-end by
/// `ui/test/wire.test.mjs` (jsdom), which this file does not duplicate.

// ---------------------------------------------------------------------------------------
// Providers
// ---------------------------------------------------------------------------------------

///|
test "providers: parser reads rows, tolerates defaults and derives is_default from default" {
  let body = "{\"providers\":[" +
    "{\"name\":\"magpie\",\"base_url\":\"https://magpie.example/v1\",\"style\":\"openai\"," +
    "\"api_tags\":[\"fast\"],\"anthropic_version\":null,\"has_credential\":true," +
    "\"is_default\":true,\"enabled\":true,\"created_at\":1,\"updated_at\":2}," +
    "{\"name\":\"claude\",\"base_url\":\"https://claude.example/v1\",\"style\":\"anthropic\"," +
    "\"has_credential\":false,\"enabled\":false}]," +
    "\"default\":\"magpie\"}"
  let list = parse_providers(body)
  assert_eq(list.length(), 2)
  assert_eq(list[0].name, "magpie")
  assert_eq(list[0].base_url, "https://magpie.example/v1")
  assert_eq(list[0].style, "openai")
  assert_eq(list[0].api_tags.join(","), "fast")
  assert_eq(list[0].anthropic_version, "")
  assert_true(list[0].has_credential)
  assert_true(list[0].is_default)
  assert_true(list[0].enabled)
  assert_eq(list[1].name, "claude")
  assert_eq(list[1].style, "anthropic")
  assert_eq(list[1].api_tags.length(), 0)
  assert_eq(list[1].anthropic_version, "")
  assert_false(list[1].has_credential)
  // A missing is_default is derived from the top-level default; a missing enabled means enabled.
  assert_true(list[1].is_default == false)
  assert_false(list[1].enabled)
  // The top-level default alone marks the matching row even when the row omits is_default.
  let derived = parse_providers(
    "{\"providers\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"default\":\"b\"}",
  )
  assert_false(derived[0].is_default)
  assert_true(derived[1].is_default)
  assert_true(derived[0].enabled)
  assert_true(derived[1].enabled)
  // A bare array (older/other shape) is tolerated; a null/missing default marks none.
  let bare = parse_providers("[{\"name\":\"only\",\"is_default\":true}]")
  assert_eq(bare.length(), 1)
  assert_true(bare[0].is_default)
  assert_eq(parse_providers("{}").length(), 0)
  assert_eq(parse_providers("not json").length(), 0)
}

///|
test "providers: create body sends name/base/style, write-only credential only when typed, and make_default only when ticked" {
  let with_key = provider_create_body(
    "magpie", "https://magpie.example/v1", "auto", "sk-secret", true,
  )
  let data = parse_json(with_key)
  assert_eq(json_string(data, "name"), "magpie")
  assert_eq(json_string(data, "base_url"), "https://magpie.example/v1")
  assert_eq(json_string(data, "style"), "auto")
  assert_true(json_bool(data, "make_default"))
  let credential = json_field(data, "credential")
  assert_eq(json_string(credential, "label"), "API key")
  assert_eq(json_string(credential, "value"), "sk-secret")
  // No `api_key`/`key` top-level field: the contract's write-only field is `credential.value`.
  assert_eq(json_string(data, "api_key"), "")
  assert_eq(json_string(data, "key"), "")
  // A blank key is omitted entirely (no empty credential object), and make_default omitted
  // when not ticked.
  let without_key = provider_create_body(
    "magpie", "https://magpie.example/v1", "openai", "", false,
  )
  let plain = parse_json(without_key)
  assert_false(without_key.contains("credential"))
  assert_false(without_key.contains("make_default"))
  assert_eq(json_string(plain, "style"), "openai")
  // The three wire styles the form offers round-trip as sent.
  for style in ["auto", "openai", "anthropic"] {
    let body = provider_create_body("p", "https://x/v1", style, "", false)
    assert_eq(json_string(parse_json(body), "style"), style)
  }
}

///|
test "providers: update body omits a blank key (keep) and sends credential.value when rotating" {
  let keep = provider_update_body("https://new.example/v1", "anthropic", "")
  let data = parse_json(keep)
  assert_eq(json_string(data, "base_url"), "https://new.example/v1")
  assert_eq(json_string(data, "style"), "anthropic")
  assert_false(keep.contains("credential"))
  // Update never carries name or make_default: the path names the provider and default is its
  // own action.
  assert_false(keep.contains("name"))
  assert_false(keep.contains("make_default"))
  let rotate = provider_update_body("https://new.example/v1", "auto", "sk-new")
  let rotated = parse_json(rotate)
  let credential = json_field(rotated, "credential")
  assert_eq(json_string(credential, "label"), "API key")
  assert_eq(json_string(credential, "value"), "sk-new")
  assert_eq(json_string(rotated, "api_key"), "")
}

///|
test "providers: style options, labels and credential facts" {
  assert_eq(provider_style_options("").join(","), "auto,openai,anthropic")
  assert_eq(provider_style_options("auto").join(","), "auto,openai,anthropic")
  assert_eq(provider_style_options("openai").join(","), "auto,openai,anthropic")
  // An unknown stored style is kept as an option so editing never silently rewrites it.
  assert_eq(
    provider_style_options("custom").join(","),
    "auto,openai,anthropic,custom",
  )
  assert_eq(provider_style_value(""), "auto")
  assert_eq(provider_style_value("auto"), "auto")
  assert_eq(provider_style_value("anthropic"), "anthropic")
  assert_eq(provider_style_text(""), "auto")
  assert_eq(provider_style_text("openai"), "openai")
  assert_eq(provider_credential_text(true, "ok"), "API key: set")
  assert_eq(provider_credential_text(false, "none"), "API key: not set")
  assert_eq(
    provider_credential_text(true, "missing"),
    "API key: set (value file missing)",
  )
  assert_eq(
    provider_credential_text(true, "symlink"),
    "API key: set (value file is a symlink)",
  )
  assert_eq(
    provider_credential_text(true, "bogus"),
    "API key: set (value file unavailable)",
  )
}

///|
test "providers: api tags, credential modes and completed create/update bodies" {
  assert_eq(parse_api_tags_text("").unwrap().join(","), "")
  assert_eq(
    parse_api_tags_text("fast, long-context").unwrap().join(","),
    "fast,long-context",
  )
  assert_eq(
    parse_api_tags_text(" fast , , long ").unwrap().join(","),
    "fast,long",
  )
  assert_eq(
    parse_api_tags_text("[\"fast\",\"long\"]").unwrap().join(","),
    "fast,long",
  )
  let expected = api_tags_error_text()
  assert_eq(parse_api_tags_text("{not json").unwrap_err(), expected)
  assert_eq(parse_api_tags_text("[\"ok\", 5]").unwrap_err(), expected)
  assert_eq(parse_api_tags_text("[\"\"]").unwrap_err(), expected)
  let too_many : Array[String] = []
  for i in 0..<33 {
    too_many.push("t" + i.to_string())
  }
  assert_eq(parse_api_tags_text(too_many.join(",")).unwrap_err(), expected)
  assert_eq(provider_tags_text_value(["fast", "long"]), "fast, long")
  assert_eq(provider_tags_text([]), "api tags: none")
  assert_eq(provider_tags_text(["fast", "long"]), "api tags: fast, long")
  assert_eq(provider_anthropic_version_text(""), "anthropic version: not set")
  assert_eq(
    provider_anthropic_version_text("2023-06-01"),
    "anthropic version: 2023-06-01",
  )
  // Credential choices: add offers new/existing; edit adds keep and (only with a stored
  // credential) clear.
  let add_modes = credential_mode_options(false, false)
  assert_eq(add_modes.length(), 2)
  assert_eq(add_modes[0].0, "new")
  assert_eq(add_modes[1].0, "existing")
  let edit_modes = credential_mode_options(true, true)
  assert_eq(edit_modes.length(), 4)
  assert_eq(edit_modes[0].0, "keep")
  assert_eq(edit_modes[3].0, "clear")
  assert_eq(credential_mode_options(true, false).length(), 3)
  // The four mutually-exclusive credential outcomes.
  assert_eq(credential_body_fields("keep", "", "", "API key").length(), 0)
  let inline = parse_json(
    Json::object(
      Map::Map([
        (
          "credential",
          credential_body_fields("keep", "sk-1", "", "API key")[0].1,
        ),
      ]),
    ).stringify(),
  )
  assert_eq(json_string(json_field(inline, "credential"), "value"), "sk-1")
  let keyword = credential_body_fields("new", " sk-2 ", "", "API key")
  assert_eq(json_string(keyword[0].1, "value"), "sk-2")
  let reference_fields = credential_body_fields(
    "existing", "sk-ignored", "sec_000000000000000000000001", "API key",
  )
  assert_eq(reference_fields.length(), 1)
  assert_eq(reference_fields[0].0, "credential_ref")
  assert_eq(
    reference_fields[0].1.stringify(),
    "\"sec_000000000000000000000001\"",
  )
  let cleared = credential_body_fields("clear", "sk-ignored", "", "API key")
  assert_eq(cleared.length(), 1)
  assert_eq(cleared[0].0, "credential")
  assert_eq(cleared[0].1.stringify(), "null")
  // Validation only rejects the cases the form promises to catch.
  assert_eq(
    credential_validation_error("keep", "", "", true, true, "API key"),
    "",
  )
  assert_eq(
    credential_validation_error("keep", "", "", false, false, "API key"),
    "",
  )
  assert_true(
    credential_validation_error("new", "", "", true, true, "API key").contains(
      "Enter a new API key",
    ),
  )
  assert_true(
    credential_validation_error("existing", "", "", true, true, "API key").contains(
      "Select an existing secret",
    ),
  )
  assert_true(
    credential_validation_error("clear", "", "", false, false, "API key").contains(
      "no stored",
    ),
  )
  // Create: tags/enabled/anthropic_version/credential_ref round-trip; blank anthropic omitted.
  let created = provider_create_body(
    "tagged",
    "https://tagged.example/v1",
    "openai",
    "",
    false,
    enabled=false,
    api_tags=["fast", "long-context"],
    anthropic_version="2023-06-01",
    credential_mode="existing",
    secret_id="sec_000000000000000000000001",
  )
  let created_data = parse_json(created)
  assert_false(json_bool(created_data, "enabled"))
  assert_eq(
    json_field(created_data, "api_tags").stringify(),
    "[\"fast\",\"long-context\"]",
  )
  assert_eq(json_string(created_data, "anthropic_version"), "2023-06-01")
  assert_eq(
    json_string(created_data, "credential_ref"),
    "sec_000000000000000000000001",
  )
  assert_false(created.contains("\"credential\""))
  assert_false(created.contains("make_default"))
  let plain = provider_create_body(
    "plain", "https://plain.example/v1", "auto", "", false,
  )
  assert_false(plain.contains("anthropic_version"))
  // Update: a blank anthropic version clears with null; tags/enabled are sent; clear uses null.
  let updated = provider_update_body(
    "https://tagged.example/v1",
    "anthropic",
    "",
    enabled=false,
    api_tags=["a", "b"],
    anthropic_version="",
    credential_mode="clear",
  )
  let updated_data = parse_json(updated)
  assert_false(json_bool(updated_data, "enabled"))
  assert_eq(json_field(updated_data, "api_tags").stringify(), "[\"a\",\"b\"]")
  assert_eq(json_field(updated_data, "anthropic_version"), Json::null())
  assert_eq(json_field(updated_data, "credential"), Json::null())
  assert_false(updated.contains("credential_ref"))
  assert_false(updated.contains("name"))
  let updated_version = parse_json(
    provider_update_body(
      "https://tagged.example/v1",
      "openai",
      "",
      anthropic_version="2024-01-01",
    ),
  )
  assert_eq(json_string(updated_version, "anthropic_version"), "2024-01-01")
}

///|
test "secrets: metadata parser, labels, create body and session provider helpers" {
  let body = "{\"secrets\":[" +
    "{\"id\":\"sec_000000000000000000000001\",\"kind\":\"provider-api-key\"," +
    "\"label\":\"shared\",\"fingerprint\":\"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789\"," +
    "\"created_at\":1797812000,\"updated_at\":1797812060}," +
    "{\"id\":\"sec_000000000000000000000002\",\"kind\":\"git-token\",\"label\":\"\"}]}"
  let rows = parse_secrets(body)
  assert_eq(rows.length(), 2)
  assert_eq(rows[0].id, "sec_000000000000000000000001")
  assert_eq(rows[0].kind, "provider-api-key")
  assert_eq(rows[0].label, "shared")
  assert_eq(rows[0].fingerprint.length(), 64)
  assert_true(rows[0].created_at != "")
  assert_true(rows[0].updated_at != "")
  assert_eq(rows[1].label, "")
  assert_eq(rows[1].created_at, "")
  assert_eq(parse_secrets("{}").length(), 0)
  assert_eq(parse_secrets("not json").length(), 0)
  assert_eq(
    parse_created_secret_id(
      "{\"secret\":{\"id\":\"sec_000000000000000000000003\"}}",
    ),
    "sec_000000000000000000000003",
  )
  assert_eq(parse_created_secret_id("{}"), "")
  // Option labels carry metadata only, and include the id so equal labels stay distinct.
  let label = secret_option_label(rows[0])
  assert_true(label.contains("shared"))
  assert_true(label.contains("sec_000000000000000000000001"))
  assert_true(label.contains("provider-api-key"))
  assert_true(label.contains("abcdef012345"))
  assert_false(label.contains("value"))
  let options = secret_select_options(rows)
  assert_eq(options.length(), 3)
  assert_eq(options[0].0, "")
  assert_eq(options[1].0, "sec_000000000000000000000001")
  assert_true(secret_select_options([])[0].1.contains("No stored secrets"))
  assert_eq(secret_label_text(""), "label: —")
  assert_eq(secret_label_text("shared"), "label: shared")
  assert_eq(secret_times_text("", ""), "")
  assert_eq(secret_times_text("c", ""), "created c")
  assert_true(secret_times_text("c", "u").contains("created c"))
  assert_true(secret_times_text("c", "u").contains("updated u"))
  // Create body carries the write-only value once and no unexpected field.
  let created = secret_create_body("git-token", "repo", "tok-secret")
  let data = parse_json(created)
  assert_eq(json_string(data, "kind"), "git-token")
  assert_eq(json_string(data, "label"), "repo")
  assert_eq(json_string(data, "value"), "tok-secret")
  assert_false(created.contains("fingerprint"))
  // Session provider bodies and labels.
  assert_eq(session_provider_body(Some("magpie")), "{\"provider\":\"magpie\"}")
  assert_eq(session_provider_body(None), "{\"provider\":null}")
  let opts = session_provider_options(["magpie", "", "claude"])
  assert_eq(opts.length(), 3)
  assert_eq(opts[0].0, "")
  assert_eq(opts[0].1, "Use default")
  assert_eq(opts[1].0, "magpie")
  assert_eq(opts[2].0, "claude")
  assert_eq(session_provider_current_text(true, ""), "Provider: default")
  assert_eq(session_provider_current_text(true, "magpie"), "Provider: magpie")
  assert_true(session_provider_current_text(false, "").contains("loading"))
}

// ---------------------------------------------------------------------------------------
// MCP servers
// ---------------------------------------------------------------------------------------

///|
test "mcp: parser reads servers, sessions allowlist shapes, tools and enabled default" {
  let body = "{\"servers\":[" +
    "{\"name\":\"search\",\"url\":\"https://mcp.example/mcp\",\"auth_header\":\"authorization\"," +
    "\"has_credential\":true,\"tools\":[{\"name\":\"search\",\"description\":\"find\",\"inputSchema\":{}},{\"name\":\"fetch\"}]," +
    "\"artifact\":null,\"enabled\":true,\"sessions\":[\"s1\",\"s2\"]}," +
    "{\"name\":\"empty\",\"url\":\"https://empty.example/mcp\",\"auth_header\":\"x-api-key\"," +
    "\"has_credential\":false,\"tools\":[],\"sessions\":null,\"enabled\":false}," +
    "{\"name\":\"bare\",\"url\":\"https://bare.example/mcp\",\"sessions\":[]}]}"
  let list = parse_mcp_servers(body)
  assert_eq(list.length(), 3)
  let search = list[0]
  assert_eq(search.name, "search")
  assert_eq(search.url, "https://mcp.example/mcp")
  assert_eq(search.auth_header, "authorization")
  assert_true(search.has_credential)
  assert_true(search.enabled)
  assert_eq(search.tools.length(), 2)
  assert_eq(json_string(search.tools[0], "name"), "search")
  assert_eq(search.sessions, Some(["s1", "s2"]))
  assert_eq(mcp_sessions_text(search.sessions), "sessions: s1, s2")
  assert_eq(mcp_sessions_text_value(search.sessions), "s1, s2")
  // No tools is a valid stored server; explicit null sessions means all sessions.
  let empty = list[1]
  assert_eq(empty.tools.length(), 0)
  assert_false(empty.enabled)
  assert_eq(empty.sessions, None)
  assert_eq(mcp_sessions_text(empty.sessions), "all sessions")
  assert_eq(mcp_sessions_text_value(empty.sessions), "")
  // An empty sessions array is treated as all sessions, and missing enabled means enabled.
  let bare = list[2]
  assert_eq(bare.sessions, Some([]))
  assert_eq(mcp_sessions_text(bare.sessions), "all sessions")
  assert_eq(mcp_sessions_text_value(bare.sessions), "")
  assert_true(bare.enabled)
  assert_eq(bare.auth_header, "")
  assert_eq(mcp_auth_header_text(""), "auth header: none (public)")
  assert_eq(mcp_auth_header_text("authorization"), "auth header: authorization")
  // Non-string allowlist entries are skipped; a bare array is tolerated.
  let odd = parse_mcp_servers(
    "[{\"name\":\"x\",\"sessions\":[\"s1\", 7, \"s2\", \"\"]}]",
  )
  assert_eq(odd[0].sessions, Some(["s1", "s2"]))
  assert_eq(parse_mcp_servers("{}").length(), 0)
}

///|
test "mcp: tool count, names and auth labels" {
  assert_eq(mcp_tools_count_text(0), "no tools")
  assert_eq(mcp_tools_count_text(1), "1 tool")
  assert_eq(mcp_tools_count_text(3), "3 tools")
  let row = parse_mcp_servers(
    "{\"servers\":[{\"name\":\"s\",\"tools\":[{\"name\":\"search\"},{\"name\":\"fetch\"}]}]}",
  )
  assert_eq(row.length(), 1)
  assert_eq(mcp_tool_names(row[0].tools), "search, fetch")
}

///|
test "mcp: create body carries name/url/auth/tools/sessions/enabled and optional write-only credential" {
  let tools = match
    parse_mcp_tools_text(
      "[{\"name\":\"search\",\"description\":\"find\",\"inputSchema\":{\"type\":\"object\"}}]",
    ) {
    Ok(value) => value
    Err(_) => Json::array([])
  }
  let body = mcp_create_body(
    "search",
    "https://mcp.example/mcp",
    "authorization",
    "tok-secret",
    tools,
    ["s1", "s2"],
    true,
  )
  let data = parse_json(body)
  assert_eq(json_string(data, "name"), "search")
  assert_eq(json_string(data, "url"), "https://mcp.example/mcp")
  assert_eq(json_string(data, "auth_header"), "authorization")
  assert_true(json_bool(data, "enabled"))
  let credential = json_field(data, "credential")
  assert_eq(json_string(credential, "label"), "Token / credential")
  assert_eq(json_string(credential, "value"), "tok-secret")
  assert_false(body.contains("api_key"))
  // tools is the array itself, preserving description/inputSchema.
  let sent_tools = json_field(data, "tools")
  let tool_rows = list_rows(
    Json::object(Map::Map([("tools", sent_tools)])),
    "tools",
  )
  assert_eq(tool_rows.length(), 1)
  assert_eq(json_string(tool_rows[0], "name"), "search")
  assert_eq(json_string(tool_rows[0], "description"), "find")
  assert_eq(
    json_field(tool_rows[0], "inputSchema").stringify(),
    "{\"type\":\"object\"}",
  )
  // sessions: an explicit allowlist is an array; an empty allowlist is null (all sessions).
  assert_eq(json_field(data, "sessions").stringify(), "[\"s1\",\"s2\"]")
  let empty = parse_json(
    mcp_create_body(
      "s",
      "https://mcp.example/mcp",
      "",
      "",
      Json::array([]),
      [],
      false,
    ),
  )
  assert_eq(json_field(empty, "sessions"), Json::null())
  assert_eq(json_field(empty, "tools").stringify(), "[]")
  assert_eq(json_string(empty, "auth_header"), "")
  assert_false(json_bool(empty, "enabled"))
  assert_false(empty.stringify().contains("credential"))
}

///|
test "mcp: update body has no name and sends every editable field (empty allowlist/tools clear)" {
  let body = mcp_update_body(
    "https://mcp.example/mcp",
    "",
    "",
    Json::array([]),
    [],
    false,
  )
  let data = parse_json(body)
  assert_false(body.contains("\"name\""))
  assert_eq(json_string(data, "url"), "https://mcp.example/mcp")
  assert_eq(json_string(data, "auth_header"), "")
  assert_eq(json_field(data, "tools").stringify(), "[]")
  assert_eq(json_field(data, "sessions"), Json::null())
  assert_false(json_bool(data, "enabled"))
  assert_false(body.contains("credential"))
  // Rotating a credential puts it in `credential.value`, never `api_key`.
  let rotated = parse_json(
    mcp_update_body(
      "https://mcp.example/mcp",
      "authorization",
      "tok-new",
      Json::array([]),
      ["s9"],
      true,
    ),
  )
  let credential = json_field(rotated, "credential")
  assert_eq(json_string(credential, "value"), "tok-new")
  assert_eq(json_string(credential, "label"), "Token / credential")
  assert_eq(json_field(rotated, "sessions").stringify(), "[\"s9\"]")
}

///|
test "mcp: tools textarea validation accepts blank, valid entries and rejects malformed lists" {
  // Blank is [] (store the server before discovery).
  assert_eq(parse_mcp_tools_text("").unwrap().stringify(), "[]")
  assert_eq(parse_mcp_tools_text("   \n ").unwrap().stringify(), "[]")
  // A valid array passes through with its extra keys intact and whitespace trimmed.
  let valid = parse_mcp_tools_text(
    " [ {\"name\": \"search\", \"description\": \"find\", \"inputSchema\": {\"type\":\"object\"}} ] ",
  ).unwrap()
  let rows = list_rows(Json::object(Map::Map([("tools", valid)])), "tools")
  assert_eq(rows.length(), 1)
  assert_eq(json_string(rows[0], "name"), "search")
  assert_eq(json_string(rows[0], "description"), "find")
  assert_eq(json_string(rows[0], "inputSchema"), "")
  assert_eq(
    json_field(rows[0], "inputSchema").stringify(),
    "{\"type\":\"object\"}",
  )
  // Invalid JSON, non-arrays, non-object entries, missing/empty names are all rejected with
  // the same clear sentence (the request is not sent).
  let expected = mcp_tools_error_text()
  assert_eq(parse_mcp_tools_text("{not json").unwrap_err(), expected)
  assert_eq(
    parse_mcp_tools_text("{\"name\":\"search\"}").unwrap_err(),
    expected,
  )
  assert_eq(parse_mcp_tools_text("\"search\"").unwrap_err(), expected)
  assert_eq(parse_mcp_tools_text("[1, 2]").unwrap_err(), expected)
  assert_eq(
    parse_mcp_tools_text("[{\"description\":\"x\"}]").unwrap_err(),
    expected,
  )
  assert_eq(parse_mcp_tools_text("[{\"name\":\"  \"}]").unwrap_err(), expected)
  assert_eq(
    parse_mcp_tools_text("[{\"name\":\"ok\"}, {\"name\":\"\"}]").unwrap_err(),
    expected,
  )
  assert_true(expected.contains("JSON array"))
  assert_true(expected.contains("name"))
}

///|
test "mcp: sessions comma list splits, trims, drops blanks and duplicates" {
  assert_eq(parse_sessions_text("").join(","), "")
  assert_eq(parse_sessions_text("   ").join(","), "")
  assert_eq(parse_sessions_text("s1, s2").join(","), "s1,s2")
  assert_eq(parse_sessions_text(" s1 ,, s2 , s1 , s3 ").join(","), "s1,s2,s3")
  assert_eq(parse_sessions_text("solo").join(","), "solo")
  // The tools textarea prefill is blank for an empty stored list, compact JSON otherwise.
  assert_eq(mcp_tools_text_value([]), "")
  let row = parse_mcp_servers(
    "{\"servers\":[{\"name\":\"s\",\"tools\":[{\"name\":\"a\"},{\"name\":\"b\"}]}]}",
  )
  assert_eq(
    mcp_tools_text_value(row[0].tools),
    "[{\"name\":\"a\"},{\"name\":\"b\"}]",
  )
  assert_eq(mcp_credential_text(true, "ok"), "credential: set")
  assert_eq(mcp_credential_text(false, "none"), "credential: not set")
  assert_eq(
    mcp_credential_text(true, "missing"),
    "credential: set (value file missing)",
  )
}

// ---------------------------------------------------------------------------------------
// Skills
// ---------------------------------------------------------------------------------------

///|
test "skills: parser, import response names, source/commit text and import body" {
  let body = "{\"skills\":[" +
    "{\"name\":\"analytics\",\"description\":\"Query data safely\",\"source\":\"git\"," +
    "\"source_url\":\"https://git.example/skills.git\",\"source_ref\":\"main\"," +
    "\"commit\":\"0123456789abcdef0123456789abcdef01234567\",\"manifest_sha256\":\"deadbeef\"," +
    "\"enabled\":true,\"created_at\":1,\"updated_at\":2}," +
    "{\"name\":\"plain\",\"description\":\"\",\"source\":\"git\",\"source_url\":\"https://x/y.git\"," +
    "\"source_ref\":null,\"commit\":\"abcdef1234\"}]}"
  let list = parse_skills(body)
  assert_eq(list.length(), 2)
  let analytics = list[0]
  assert_eq(analytics.name, "analytics")
  assert_eq(analytics.description, "Query data safely")
  assert_eq(analytics.source, "git")
  assert_eq(analytics.source_url, "https://git.example/skills.git")
  assert_eq(analytics.source_ref, "main")
  assert_true(analytics.enabled)
  // The card shows a short commit and keeps the full 40-hex value for the title.
  assert_eq(short_commit(analytics.commit), "01234567")
  assert_eq(skill_commit_text(analytics.commit), "commit 01234567")
  assert_eq(
    skill_source_text(analytics),
    "git https://git.example/skills.git @ main",
  )
  // A short/absent commit and no ref are rendered honestly.
  let plain = list[1]
  assert_eq(plain.source_ref, "")
  assert_eq(short_commit(plain.commit), "abcdef12")
  assert_eq(skill_commit_text(plain.commit), "commit abcdef12")
  assert_eq(skill_source_text(plain), "git https://x/y.git")
  assert_eq(skill_commit_text(""), "commit unknown")
  assert_eq(short_commit(""), "")
  assert_eq(skill_description_text(""), "No description")
  assert_eq(skill_description_text("  "), "No description")
  assert_eq(skill_description_text("Reads logs"), "Reads logs")
  // A skill with an unknown/blank source falls back to what the API sent.
  let blank = parse_skills(
      "[{\"name\":\"x\",\"source\":\"\",\"source_url\":\"\"}]",
    )[0]
  assert_eq(skill_source_text(blank), "unknown")
  assert_eq(parse_skills("{}").length(), 0)
  // Imported names come from `imported` only; malformed entries are skipped.
  let imported = parse_imported_names(
    "{\"imported\":[{\"name\":\"analytics\"},{\"name\":\"\"},{\"name\":\"notes\"}],\"skills\":[{\"name\":\"ignored\"}]}",
  )
  assert_eq(imported.join(","), "analytics,notes")
  assert_eq(
    imported_skills_text(imported),
    "imported 2 skills: analytics, notes",
  )
  assert_eq(imported_skills_text(["one"]), "imported 1 skill: one")
  assert_eq(imported_skills_text([]), "no skills were imported")
  // Import body: url always, ref/name omitted when blank.
  let minimal = skill_import_body("https://git.example/skills.git", "", "")
  let data = parse_json(minimal)
  assert_eq(json_string(data, "url"), "https://git.example/skills.git")
  assert_false(minimal.contains("\"ref\""))
  assert_false(minimal.contains("\"name\""))
  let full = parse_json(
    skill_import_body("https://git.example/skills.git", "v2", "analytics"),
  )
  assert_eq(json_string(full, "ref"), "v2")
  assert_eq(json_string(full, "name"), "analytics")
}

// ---------------------------------------------------------------------------------------
// Toolhost
// ---------------------------------------------------------------------------------------

///|
test "toolhost: parser accepts the direct object (and a wrapper), labels facts honestly" {
  let direct = parse_toolhost(
    "{\"mode\":\"managed\",\"url\":\"http://limes-toolhost:19876/mcp\",\"image\":\"limes-toolhost:dev\",\"status\":\"running\",\"detail\":\"container is running\",\"updated_at\":1797812000}",
  ).unwrap()
  assert_eq(direct.mode, "managed")
  assert_eq(direct.url, "http://limes-toolhost:19876/mcp")
  assert_eq(direct.image, "limes-toolhost:dev")
  assert_eq(direct.status, "running")
  assert_eq(direct.detail, "container is running")
  let wrapped = parse_toolhost(
    "{\"toolhost\":{\"mode\":\"external\",\"url\":\"http://127.0.0.1:19876/mcp\",\"status\":\"external\",\"detail\":\"\"}}",
  ).unwrap()
  assert_eq(wrapped.mode, "external")
  assert_eq(wrapped.image, "")
  // Non-object / non-JSON answers are None rather than a ghost status.
  assert_true(parse_toolhost("") is None)
  assert_true(parse_toolhost("not json") is None)
  assert_true(parse_toolhost("[]") is None)
  // Labels and fact text.
  assert_eq(toolhost_status_text(""), "unknown")
  assert_eq(toolhost_status_text("running"), "running")
  assert_eq(toolhost_mode_text(""), "unknown")
  assert_eq(toolhost_mode_text("managed"), "managed")
  assert_eq(toolhost_url_text(""), "url: not set")
  assert_eq(toolhost_url_text("http://x/mcp"), "url: http://x/mcp")
  assert_eq(toolhost_image_text(""), "image: not set")
  assert_eq(
    toolhost_image_text("limes-toolhost:dev"),
    "image: limes-toolhost:dev",
  )
  assert_eq(toolhost_status_tone("running"), "ok")
  assert_eq(toolhost_status_tone("starting"), "warn")
  assert_eq(toolhost_status_tone("failed"), "danger")
  assert_eq(toolhost_status_tone("stopped"), "muted")
  assert_eq(toolhost_status_tone("unsupported"), "muted")
  assert_eq(toolhost_status_tone("external"), "muted")
  assert_eq(toolhost_status_tone(""), "muted")
}

///|
test "toolhost: start/stop/restart availability follows mode and status; external never managed" {
  let info = fn(
    mode : String,
    status : String,
    detail : String,
  ) -> ToolhostInfo {
    { mode, url: "", image: "", status, detail, }
  }
  let stopped = Some(info("managed", "stopped", ""))
  let running = Some(info("managed", "running", ""))
  let starting = Some(info("managed", "starting", ""))
  let failed = Some(info("managed", "failed", "image not found"))
  let unsupported = Some(
    info("managed", "unsupported", "K8s toolhost is out of scope"),
  )
  let external = Some(info("external", "external", ""))
  // Stopped: Start and Restart are available, Stop is not.
  assert_true(toolhost_can_start(stopped, false))
  assert_false(toolhost_can_stop(stopped, false))
  assert_true(toolhost_can_restart(stopped, false))
  // Running: Stop and Restart are available, Start is not.
  assert_false(toolhost_can_start(running, false))
  assert_true(toolhost_can_stop(running, false))
  assert_true(toolhost_can_restart(running, false))
  // Starting: Stop is available (cancel) and Restart is; Start is not.
  assert_false(toolhost_can_start(starting, false))
  assert_true(toolhost_can_stop(starting, false))
  assert_true(toolhost_can_restart(starting, false))
  // Failed/unsupported: Start and Restart are available, Stop is not.
  assert_true(toolhost_can_start(failed, false))
  assert_false(toolhost_can_stop(failed, false))
  assert_true(toolhost_can_restart(failed, false))
  assert_true(toolhost_can_start(unsupported, false))
  assert_false(toolhost_can_stop(unsupported, false))
  assert_true(toolhost_can_restart(unsupported, false))
  // External override: the console does not manage it, so all three are disabled.
  assert_false(toolhost_can_start(external, false))
  assert_false(toolhost_can_stop(external, false))
  assert_false(toolhost_can_restart(external, false))
  // Not loaded yet: every action is disabled until the mode/status is known.
  assert_false(toolhost_can_start(None, false))
  assert_false(toolhost_can_stop(None, false))
  assert_false(toolhost_can_restart(None, false))
  // Busy always disables, even for a state where the action would otherwise be allowed.
  assert_false(toolhost_can_start(stopped, true))
  assert_false(toolhost_can_stop(running, true))
  assert_false(toolhost_can_restart(running, true))
  // Titles explain why; external and busy say so.
  assert_eq(
    toolhost_start_title(external, false),
    "This is an external toolhost (LIMES_TOOLHOST_URL); the console does not manage it",
  )
  assert_eq(
    toolhost_start_title(running, false),
    "The managed toolhost is already running",
  )
  assert_eq(
    toolhost_start_title(stopped, false),
    "Start the managed toolhost container on the console network",
  )
  assert_eq(
    toolhost_stop_title(stopped, false),
    "The managed toolhost is not running",
  )
  assert_eq(
    toolhost_stop_title(running, false),
    "Stop the managed toolhost container",
  )
  assert_eq(
    toolhost_restart_title(failed, false),
    "Restart the managed toolhost container",
  )
  assert_eq(
    toolhost_start_title(stopped, true),
    "A toolhost request is already in flight",
  )
  assert_eq(
    toolhost_start_title(None, false),
    "Toolhost status is not loaded yet; Refresh first",
  )
  assert_eq(toolhost_action_what("start"), "start the toolhost")
  assert_eq(toolhost_action_what("stop"), "stop the toolhost")
  assert_eq(toolhost_action_what("restart"), "restart the toolhost")
  assert_eq(toolhost_action_what("other"), "other")
}

///|
test "toolhost: result text distinguishes running/stopped/starting from soft failures" {
  let info = fn(status : String, detail : String) -> ToolhostInfo {
    { mode: "managed", url: "", image: "", status, detail, }
  }
  let (running_text, running_ok) = toolhost_result_text(
    "start",
    info("running", ""),
  )
  assert_eq(running_text, "toolhost is running")
  assert_true(running_ok)
  let (stop_text, stop_ok) = toolhost_result_text("stop", info("stopped", ""))
  assert_eq(stop_text, "toolhost stopped")
  assert_true(stop_ok)
  let (start_text, start_ok) = toolhost_result_text(
    "restart",
    info("starting", ""),
  )
  assert_eq(start_text, "toolhost is starting")
  assert_true(start_ok)
  // A 200 with status failed/unsupported is a soft failure: error colour + the console's
  // detail, never "success".
  let (failed_text, failed_ok) = toolhost_result_text(
    "start",
    info("failed", "container limes-toolhost exited 125: image not found"),
  )
  assert_false(failed_ok)
  assert_eq(
    failed_text, "start the toolhost did not succeed: container limes-toolhost exited 125: image not found",
  )
  let (unsupported_text, unsupported_ok) = toolhost_result_text(
    "restart",
    info("unsupported", ""),
  )
  assert_false(unsupported_ok)
  assert_eq(
    unsupported_text, "restart the toolhost did not succeed: unsupported",
  )
  let (external_text, external_ok) = toolhost_result_text("start", {
    mode: "external",
    url: "",
    image: "",
    status: "external",
    detail: "",
  })
  assert_true(external_ok)
  assert_true(external_text.contains("external"))
  assert_true(external_text.contains("LIMES_TOOLHOST_URL"))
}

// ---------------------------------------------------------------------------------------
// Shared error text
// ---------------------------------------------------------------------------------------

///|
test "error text: uses the console's own error sentence verbatim and the HTTP status" {
  assert_eq(
    registry_error_text(
      "save the provider", 409, "{\"error\":\"provider \\\"magpie\\\" already exists\"}",
    ),
    "could not save the provider (HTTP 409): provider \"magpie\" already exists",
  )
  // A non-JSON body falls back to the raw body.
  assert_eq(
    registry_error_text("start the toolhost", 500, "upstream exploded"),
    "could not start the toolhost (HTTP 500): upstream exploded",
  )
  assert_eq(
    registry_error_text("import skills", 400, "{}"),
    "could not import skills (HTTP 400): {}",
  )
  assert_eq(
    registry_network_text("load providers", "boom"),
    "could not load providers: boom",
  )
}
