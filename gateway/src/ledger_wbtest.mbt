// Gateway ledger tests: hashing, chain, field order, usage shapes, strict mode and model reads.
// Whitebox: same package as main.mbt, so the private helpers are visible. `moon test`
// (native) runs them; the release build does not include `*_wbtest.mbt`.

///|
test "ledger: sha256 matches the FIPS 180-4 test vectors" {
  @debug.assert_eq(
    sha256_hex(@utf8.encode("")),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  @debug.assert_eq(
    sha256_hex(@utf8.encode("abc")),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
  // Two-block message: exercises the padding boundary.
  @debug.assert_eq(
    sha256_hex(
      @utf8.encode("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    ),
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
  )
}

///|
test "ledger: is_hex_hash accepts exactly 64 lowercase hex chars" {
  @debug.assert_eq(is_hex_hash(genesis_hash), true)
  @debug.assert_eq(
    is_hex_hash(
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    ),
    true,
  )
  @debug.assert_eq(
    is_hex_hash(
      "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
    ),
    false,
  )
  @debug.assert_eq(is_hex_hash("abc"), false)
  @debug.assert_eq(
    is_hex_hash(
      "g123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    ),
    false,
  )
  @debug.assert_eq(is_hex_hash(""), false)
}

///|
test "ledger: the body's field order is the documented format" {
  let usage : Usage = {
    input_tokens: 12,
    output_tokens: 34,
    cached_tokens: 5,
    cost_usd: Some(0.25),
  }
  let body = ledger_body(
    1_700_000_123_456UL,
    "gpt-4o",
    "alice",
    usage,
    200,
    7,
    None,
  )
  @debug.assert_eq(
    body, "{\"ts\":1700000123,\"model\":\"gpt-4o\",\"owner\":\"alice\",\"input_tokens\":12,\"output_tokens\":34,\"cached_tokens\":5,\"cost_usd\":0.25,\"status\":200,\"duration_ms\":7}",
  )
}

///|
test "ledger: owner sits between model and input_tokens, and is omitted when empty" {
  let usage : Usage = {
    input_tokens: 1,
    output_tokens: 2,
    cached_tokens: 0,
    cost_usd: None,
  }
  let with_owner = ledger_body(1_000UL, "m", "alice", usage, 200, 3, None)
  @debug.assert_eq(
    with_owner.contains(
      ",\"model\":\"m\",\"owner\":\"alice\",\"input_tokens\":1",
    ),
    true,
  )
  let without_owner = ledger_body(1_000UL, "m", "", usage, 200, 3, None)
  @debug.assert_eq(without_owner.contains("\"owner\""), false)
  @debug.assert_eq(
    without_owner.contains(",\"model\":\"m\",\"input_tokens\":1"),
    true,
  )
}

///|
test "ledger: cost is null or a number, and error only on a failure" {
  let zero : Usage = {
    input_tokens: 0,
    output_tokens: 0,
    cached_tokens: 0,
    cost_usd: None,
  }
  let ok = ledger_body(2_000UL, "m", "", zero, 200, 1, None)
  @debug.assert_eq(ok.contains("\"cost_usd\":null"), true)
  @debug.assert_eq(ok.contains("\"error\""), false)
  let priced = ledger_body(
    2_000UL,
    "m",
    "",
    {
      input_tokens: 3,
      output_tokens: 4,
      cached_tokens: 0,
      cost_usd: Some(0.5),
    },
    200,
    1,
    None,
  )
  @debug.assert_eq(priced.contains("\"cost_usd\":0.5"), true)
  // A failure is the same line with zero usage, non-2xx status and the provider's message last.
  let failed = ledger_body(2_000UL, "m", "", zero, 429, 1, Some("rate limited"))
  @debug.assert_eq(failed.contains("\"status\":429"), true)
  @debug.assert_eq(failed.has_suffix(",\"error\":\"rate limited\"}"), true)
}

///|
test "ledger: the line links prev and hashes the text up to it" {
  let usage : Usage = {
    input_tokens: 1,
    output_tokens: 2,
    cached_tokens: 0,
    cost_usd: None,
  }
  let body = ledger_body(1_000UL, "m", "", usage, 200, 3, None)
  let (line, hash) = ledger_line(body, genesis_hash)
  // The canonical text is the body with prev added, still ending in one `}`.
  let inner = body[:body.length() - 1].to_owned()
  let hashed = inner + ",\"prev\":\"" + genesis_hash + "\"}"
  @debug.assert_eq(hash, sha256_hex(@utf8.encode(hashed)))
  @debug.assert_eq(
    line,
    hashed[:hashed.length() - 1].to_owned() + ",\"hash\":\"" + hash + "\"}\n",
  )
  // And what would be written parses, carrying the two chain fields.
  match @json.parse(line[:line.length() - 1]) {
    @json.Json::Object(m) => {
      @debug.assert_eq(json_str(m, "prev").unwrap_or(""), genesis_hash)
      @debug.assert_eq(json_str(m, "hash").unwrap_or(""), hash)
      @debug.assert_eq(is_hex_hash(hash), true)
    }
    _ => fail("the ledger line is not a JSON object")
  }
}

///|
test "ledger: two lines chain through the first hash" {
  let usage : Usage = {
    input_tokens: 1,
    output_tokens: 2,
    cached_tokens: 0,
    cost_usd: None,
  }
  let body1 = ledger_body(1_000UL, "m", "", usage, 200, 1, None)
  let body2 = ledger_body(2_000UL, "m", "", usage, 200, 2, None)
  let (line1, hash1) = ledger_line(body1, genesis_hash)
  let (line2, hash2) = ledger_line(body2, hash1)
  @debug.assert_eq(is_hex_hash(hash1), true)
  @debug.assert_eq(is_hex_hash(hash2), true)
  @debug.assert_eq(hash1 == hash2, false)
  @debug.assert_eq(line2.contains("\"prev\":\"" + hash1 + "\""), true)
  // Independently: the second hash covers the second body plus the first line's hash.
  let inner2 = body2[:body2.length() - 1].to_owned()
  @debug.assert_eq(
    hash2,
    sha256_hex(@utf8.encode(inner2 + ",\"prev\":\"" + hash1 + "\"}")),
  )
  match @json.parse(line1[:line1.length() - 1]) {
    @json.Json::Object(m) =>
      @debug.assert_eq(json_str(m, "prev").unwrap_or(""), genesis_hash)
    _ => fail("the first ledger line is not a JSON object")
  }
}

///|
test "usage: both provider shapes are read, including cached tokens" {
  let openai = @json.parse(
    "{\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":3}}}",
  )
  match openai {
    @json.Json::Object(m) => {
      let u = parse_usage(m)
      @debug.assert_eq(u.input_tokens, 10)
      @debug.assert_eq(u.output_tokens, 20)
      @debug.assert_eq(u.cached_tokens, 3)
      match u.cost_usd {
        None => ()
        Some(_) => fail("a body without a cost field must not invent one")
      }
    }
    _ => fail("expected a JSON object")
  }
  let anthropic = @json.parse(
    "{\"usage\":{\"input_tokens\":7,\"output_tokens\":8,\"cache_read_input_tokens\":9}}",
  )
  match anthropic {
    @json.Json::Object(m) => {
      let u = parse_usage(m)
      @debug.assert_eq(u.input_tokens, 7)
      @debug.assert_eq(u.output_tokens, 8)
      @debug.assert_eq(u.cached_tokens, 9)
    }
    _ => fail("expected a JSON object")
  }
}

///|
test "usage: absent fields are zero and cost can come from three names" {
  let empty = @json.parse("{}")
  match empty {
    @json.Json::Object(m) => {
      let u = parse_usage(m)
      @debug.assert_eq(u.input_tokens, 0)
      @debug.assert_eq(u.output_tokens, 0)
      @debug.assert_eq(u.cached_tokens, 0)
      match u.cost_usd {
        None => ()
        Some(_) => fail("no usage object means no cost")
      }
    }
    _ => fail("expected a JSON object")
  }
  let names : Array[String] = [
    "{\"usage\":{\"cost\":0.5}}", "{\"usage\":{\"cost_usd\":0.25}}", "{\"usage\":{\"cost_details\":{\"total\":0.75}}}",
    "{\"usage\":{\"cost_details\":{\"total_cost\":1.5}}}",
  ]
  for body in names {
    match @json.parse(body) {
      @json.Json::Object(m) =>
        match parse_usage(m).cost_usd {
          Some(_) => ()
          None => fail("expected a cost from " + body)
        }
      _ => fail("expected a JSON object")
    }
  }
}

///|
test "error: a provider message, a type, a string and the status fallback" {
  let message = match
    @json.parse("{\"error\":{\"message\":\"boom\",\"type\":\"server_error\"}}") {
    @json.Json::Object(m) => m
    _ => fail("expected a JSON object")
  }
  @debug.assert_eq(parse_error(message, 400, None), "boom")
  let typed = match @json.parse("{\"error\":{\"type\":\"server_error\"}}") {
    @json.Json::Object(m) => m
    _ => fail("expected a JSON object")
  }
  @debug.assert_eq(parse_error(typed, 400, None), "server_error")
  let text = match @json.parse("{\"error\":\"plain failure\"}") {
    @json.Json::Object(m) => m
    _ => fail("expected a JSON object")
  }
  @debug.assert_eq(parse_error(text, 400, None), "plain failure")
  let empty = match @json.parse("{}") {
    @json.Json::Object(m) => m
    _ => fail("expected a JSON object")
  }
  @debug.assert_eq(parse_error(empty, 429, None), "upstream status 429")
  @debug.assert_eq(
    parse_error(empty, 502, Some("upstream unreachable")),
    "upstream unreachable",
  )
  let blank = match @json.parse("{\"error\":{\"message\":\"\"}}") {
    @json.Json::Object(m) => m
    _ => fail("expected a JSON object")
  }
  @debug.assert_eq(parse_error(blank, 500, None), "upstream status 500")
}

///|
test "model: request_model reads only a JSON object's model field" {
  @debug.assert_eq(
    request_model("{\"model\":\"claude-3-5-sonnet\"}"),
    "claude-3-5-sonnet",
  )
  @debug.assert_eq(request_model(""), "")
  @debug.assert_eq(request_model("{not json"), "")
  @debug.assert_eq(request_model("[1,2]"), "")
  @debug.assert_eq(request_model("{}"), "")
}

///|
test "strict: only a strict gateway refuses an unrecorded call, with a 500" {
  let lenient : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: [],
    version: "v",
    audit: "/audit/usage.jsonl",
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
  let strict : Cfg = {
    key: "k",
    base: "b",
    style: "openai",
    tags: [],
    version: "v",
    audit: "/audit/usage.jsonl",
    audit_strict: true,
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
  match unrecorded_status(lenient, false) {
    None => ()
    Some(_) => fail("a lenient gateway must serve the response")
  }
  match unrecorded_status(lenient, true) {
    None => ()
    Some(_) => fail("a lenient gateway must serve the response")
  }
  match unrecorded_status(strict, true) {
    None => ()
    Some(_) => fail("a recorded call must be served")
  }
  match unrecorded_status(strict, false) {
    Some(code) => @debug.assert_eq(code, 500)
    None => fail("a strict gateway must refuse an unrecorded call")
  }
}

///|
test "strict: the refusal carries the gateway's error shape, not the upstream's" {
  let text = json_error(unrecorded_refusal_message)
  match @json.parse(text) {
    @json.Json::Object(m) =>
      match m.get("error") {
        Some(@json.Json::Object(e)) => {
          let message = json_str(e, "message").unwrap_or("")
          @debug.assert_eq(message, unrecorded_refusal_message)
          @debug.assert_eq(message.contains("LIMES_AUDIT_STRICT=1"), true)
          @debug.assert_eq(message.contains("refused"), true)
        }
        _ => fail("expected error to be an object")
      }
    _ => fail("expected a JSON object")
  }
}
