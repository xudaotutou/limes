// Gateway request masking tests: private keys and API keys in model requests are masked
// before they leave the process, the body stays valid JSON, and the values come back in
// the provider's reply. Whitebox: same package as main.mbt.

///|
fn test_redactor() -> Redactor raise {
  match Redactor::new(false) {
    Ok(r) => r
    Err(e) => fail(e)
  }
}

///|
fn first_placeholder(s : String) -> String raise {
  match s.find("{{MOONLEAK_") {
    Some(i) => {
      let rest = s[i:].to_owned()
      match rest.find("}}") {
        Some(j) => rest[:j + 2].to_owned()
        None => fail("a placeholder without its closing braces")
      }
    }
    None => fail("no placeholder in the masked body")
  }
}

///|
fn reply_with_placeholder(placeholder : String) -> String {
  @json.Json::object({
    "id": @json.Json::string("chatcmpl-test"),
    "choices": @json.Json::array([
      @json.Json::object({
        "index": @json.Json::number(0),
        "message": @json.Json::object({
          "role": @json.Json::string("assistant"),
          "content": @json.Json::string("here it is: \{placeholder}"),
        }),
      }),
    ]),
  }).stringify()
}

///|
fn reply_content(reply : String) -> String raise {
  let parsed = @json.parse(reply) catch {
    _ => fail("the restored reply is not JSON")
  }
  match parsed {
    @json.Json::Object(m) => {
      let choices = match m.get("choices") {
        Some(@json.Json::Array(a)) => a
        _ => fail("the reply has no choices")
      }
      let first = match choices[0] {
        @json.Json::Object(o) => o
        _ => fail("the first choice is not an object")
      }
      let message = match json_obj(first, "message") {
        Some(x) => x
        None => fail("the choice has no message")
      }
      match json_str(message, "content") {
        Some(c) => c
        None => fail("the message has no content")
      }
    }
    _ => fail("the reply is not a JSON object")
  }
}

///|
fn openai_body(content : String) -> String {
  @json.Json::object({
    "model": @json.Json::string("gpt-4o"),
    "messages": @json.Json::array([
      @json.Json::object({
        "role": @json.Json::string("user"),
        "content": @json.Json::string(content),
      }),
    ]),
  }).stringify()
}

///|
test "redact: an API key in a model request never reaches the provider" {
  let redactor = test_redactor()
  let api_key = "sk-proj-9Xk2mPq7vL4nR8wT1zB5cY3fH6jD0sA9eU2iO4"
  let body = openai_body("my key is \{api_key} please use it")
  let masked = redactor.mask_request(body)
  @debug.assert_eq(masked.contains(api_key), false)
  @debug.assert_eq(masked.contains("{{MOONLEAK_"), true)
  // The body stays JSON the provider can parse.
  ignore(@json.parse(masked) catch { _ => fail("masking broke the JSON body") })
  // The provider echoes the placeholder; the caller gets the key back.
  let placeholder = first_placeholder(masked)
  let reply = reply_with_placeholder(placeholder)
  let restored = redactor.restore_response(reply)
  @debug.assert_eq(restored.contains(placeholder), false)
  @debug.assert_eq(reply_content(restored).contains(api_key), true)
}

///|
test "redact: a PEM private key is masked as a block and restored into a JSON reply" {
  let redactor = test_redactor()
  let pem = "-----BEGIN PRIVATE KEY-----\n" +
    "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n" +
    "-----END PRIVATE KEY-----"
  let body = openai_body("deploy with this:\n\{pem}\nthanks")
  let masked = redactor.mask_request(body)
  @debug.assert_eq(masked.contains("BEGIN PRIVATE KEY"), false)
  @debug.assert_eq(masked.contains("MIIEvQIBADAN"), false)
  @debug.assert_eq(masked.contains("{{MOONLEAK_"), true)
  ignore(
    @json.parse(masked) catch {
      _ => fail("masking a PEM key broke the JSON body")
    },
  )
  let placeholder = first_placeholder(masked)
  let reply = reply_with_placeholder(placeholder)
  let restored = redactor.restore_response(reply)
  // The restored reply is still valid JSON and its decoded content has the whole key.
  let content = reply_content(restored)
  @debug.assert_eq(content.contains("BEGIN PRIVATE KEY"), true)
  @debug.assert_eq(content.contains("MIIEvQIBADAN"), true)
  @debug.assert_eq(content.contains("END PRIVATE KEY"), true)
  @debug.assert_eq(content.contains("\n"), true)
}

///|
test "redact: the same secret gets the same placeholder across turns" {
  let redactor = test_redactor()
  let api_key = "sk-proj-9Xk2mPq7vL4nR8wT1zB5cY3fH6jD0sA9eU2iO4"
  let first = redactor.mask_request(openai_body("key: \{api_key}"))
  let second = redactor.mask_request(openai_body("again: \{api_key}"))
  @debug.assert_eq(first_placeholder(first), first_placeholder(second))
}

///|
test "redact: only JSON and text responses are candidates for restoration" {
  @debug.assert_eq(response_may_be_restored("application/json"), true)
  @debug.assert_eq(
    response_may_be_restored("application/json; charset=utf-8"),
    true,
  )
  @debug.assert_eq(response_may_be_restored("text/event-stream"), true)
  @debug.assert_eq(response_may_be_restored(""), true)
  @debug.assert_eq(response_may_be_restored("image/png"), false)
  @debug.assert_eq(response_may_be_restored("application/octet-stream"), false)
}

///|
test "redact: a body that is not JSON still has its secrets masked" {
  let redactor = test_redactor()
  let api_key = "sk-proj-9Xk2mPq7vL4nR8wT1zB5cY3fH6jD0sA9eU2iO4"
  let masked = redactor.mask_request("not json, key \{api_key}")
  @debug.assert_eq(masked.contains(api_key), false)
  @debug.assert_eq(masked.contains("{{MOONLEAK_"), true)
}
