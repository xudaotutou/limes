// Request masking: what the gateway sends a provider has the secrets in it replaced with
// placeholders, and what the provider says back has them put back.
//
// The model's commands run in the sandbox and can paste a private key or an API key into a
// prompt, or a tool output can carry one. Masking happens here -- in the one process outside
// the sandbox that sees the whole request and response -- so the provider never sees it,
// while the host and the agent still do. The mapping lives in this process's memory only;
// nothing is written to the ledger or to disk.
//
// Off by default (`LIMES_GATEWAY_REDACT=1` turns it on). When on, it fails closed: an engine
// that cannot start stops the gateway before it serves, and a request that cannot be masked
// is never forwarded as written.

///|
struct Redactor {
  engine : @moonleak.Engine
  vault : @moonleak.Vault
}

///|
fn Redactor::new(include_pii : Bool) -> Result[Redactor, String] {
  let engine = @moonleak.Engine::default(include_pii~) catch {
    err =>
      return Err("the redaction engine could not initialise: \{err.message()}")
  }
  Ok({ engine, vault: @moonleak.Vault::new(), })
}

///|
/// Mask one model request body. The `.json` file name makes MoonLeak use its JSON syntax
/// mode, so escaped PEM blocks are matched and the body stays valid JSON. The tags the
/// gateway adds are already in `body`; the provider key is a header and never enters this
/// text.
fn Redactor::mask_request(self : Redactor, body : String) -> String {
  let (masked, _) = self.engine.redact_with_vault_and_map(
    body,
    self.vault,
    file="request.json",
  )
  masked
}

///|
/// Put every placeholder this process made back in a provider response. The vault tolerates
/// whitespace and case drift in placeholders an LLM echoed.
fn Redactor::restore_response(self : Redactor, body : String) -> String {
  self.vault.restore(body)
}

///|
/// Whether a response body is text that may carry a placeholder. Provider JSON and
/// text/event-stream responses are restored; an unexpected binary is left byte-for-byte.
fn response_may_be_restored(content_type : String) -> Bool {
  let ct = content_type.to_lower()
  ct.length() == 0 || ct.contains("json") || ct.has_prefix("text/")
}
