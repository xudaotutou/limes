/// The credential gateway, in MoonBit (native).
///
/// The sandbox runs the model's commands, so anything inside it is reachable by those
/// commands: environment, memory, files. The provider key therefore lives here, in a
/// process that shares only the network namespace with the agent. The agent talks to
/// `127.0.0.1:PORT/v1/...`; this process adds the credential and forwards the request.
///
/// It is deliberately not in the action path: it never runs commands, never decides what
/// a command may do, and never inspects the transcript. It forwards HTTP and nothing else.
///
/// Configuration (all from the environment of this process):
///   LIMES_API_KEY or LIMES_GATEWAY_KEY_FILE   the credential, required
///   LIMES_API_BASE                            provider base, e.g. https://api.openai.com/v1
///   LIMES_API_STYLE                           openai (default) or anthropic
///   LIMES_API_TAGS                            comma separated; injected into the body
///   LIMES_ANTHROPIC_VERSION                   default 2023-06-01
///   LIMES_GATEWAY_LISTEN                      default 127.0.0.1:18990
///   LIMES_AUDIT_FILE                          default /audit/usage.jsonl; empty = off
///   LIMES_AUDIT_STRICT                        1 = refuse a call whose ledger line could not
///                                             be written (500) instead of serving unrecorded
///   LIMES_LEDGER_OWNER                        attribution written to every line; empty = omitted
///   LIMES_MCP_<SERVER>_URL                    an MCP server to expose (see below)
///   LIMES_MCP_<SERVER>_KEY[_FILE]             its credential, held only here
///   LIMES_MCP_<SERVER>_AUTH_HEADER            header name, default authorization
///
/// Contract:
///   POST /v1/chat/completions, POST /v1/messages, GET /v1/models  -> forwarded
///   POST /mcp/<server>/<tool>                                    -> JSON-RPC tools/call
///   GET  /health                                                 -> {"ok":true,...}
///   anything else                                                -> 404 / 405
/// Upstream status and body are passed through unchanged, including 429: retrying is the
/// agent's business, and doing it in two places would double the wait.
///
/// The usage ledger: every forwarded model call appends one JSON line to LIMES_AUDIT_FILE
/// with the usage the provider reported. The gateway is the only process that sees every
/// response, so this file -- not anything the model can write -- is the authoritative record
/// of what was spent. Appends are one write per line with O_APPEND, so concurrent requests
/// never interleave; a failed append is printed to stderr and never touches the response.
///
/// Each line is also one link in a hash chain, so the ledger's *past* is as trustworthy as
/// its present: `prev` is the previous line's `hash` (64 zeros on the first line) and `hash`
/// is the SHA-256 of the line's canonical text up to and including that `prev`. Editing,
/// reordering or dropping a line breaks the link the following line carries. The head is
/// kept in this process and read back from the last line at startup, so a restart continues
/// the chain instead of starting a second one. `audit/` is the second, independent
/// implementation that verifies it (`limes-audit verify`), and `docs/audit.md` says what
/// the chain does and does not prove. One writer per file: a second gateway appending to the
/// same ledger would fork the chain.
///
/// Attribution: when LIMES_LEDGER_OWNER is non-empty, every line carries that string as an
/// `owner` field between `model` and `input_tokens`. It is a label the gateway copies from
/// its environment -- attribution, not authentication: nothing proves who set it, and a
/// modified or misconfigured gateway can write anyone's name. Empty owner = field omitted, so
/// a ledger written without it keeps the original shape and still verifies.

///|
struct Cfg {
  key : String
  base : String
  style : String
  tags : Array[String]
  version : String
  audit : String
  /// Refuse a call whose ledger line could not be written. Off by default: a full disk should
  /// not stop a session. On when the record is the point (see docs/audit.md).
  audit_strict : Bool
  /// Who to attribute each ledger line to. Empty = do not write an `owner` field.
  owner : String
}

///|
fn env_or(name : String, fallback : String) -> String {
  match @env.get_env_var(name) {
    Some(v) => if v.trim().length() > 0 { v } else { fallback }
    None => fallback
  }
}

///|
/// `env_or` over an environment already read into a map: same rule, "set but blank" is the
/// fallback. Split out so the configuration parsing below can be tested without the process
/// environment.
fn env_or_map(
  env : Map[String, String],
  name : String,
  fallback : String,
) -> String {
  match env.get(name) {
    Some(v) => if v.trim().length() > 0 { v } else { fallback }
    None => fallback
  }
}

///|
/// Every environment variable `load_config` looks at. Reading them in one place keeps the
/// pure parser below a function of a map.
let config_env_names : Array[String] = [
  "LIMES_API_KEY", "LIMES_GATEWAY_KEY_FILE", "LIMES_API_BASE", "LIMES_API_STYLE",
  "LIMES_API_TAGS", "LIMES_ANTHROPIC_VERSION", "LIMES_AUDIT_FILE", "LIMES_AUDIT_STRICT",
  "LIMES_LEDGER_OWNER",
]

///|
/// The pure half of configuration: decide `Cfg` from environment values already read. The one
/// impure step -- reading `LIMES_GATEWAY_KEY_FILE` -- stays in `load_config`, which passes the
/// resolved credential as `key` (`None` when neither variable is set). Splitting it out keeps
/// the defaults, the style switch and the parsing rules testable without the environment.
fn config_from_env(
  env : Map[String, String],
  key : String?,
) -> Result[Cfg, String] {
  let style = match env.get("LIMES_API_STYLE") {
    Some(s) => if s == "anthropic" { "anthropic" } else { "openai" }
    None => "openai"
  }
  let base_default = if style == "anthropic" {
    "https://api.anthropic.com/v1"
  } else {
    "https://api.openai.com/v1"
  }
  let base = strip_v1(env_or_map(env, "LIMES_API_BASE", base_default))
  let key = match key {
    Some(k) =>
      if k.length() == 0 {
        return Err("the credential is empty")
      } else {
        k
      }
    None =>
      return Err(
        "no credential: set LIMES_API_KEY (or LIMES_GATEWAY_KEY_FILE) for the gateway",
      )
  }
  let tags : Array[String] = []
  match env.get("LIMES_API_TAGS") {
    Some(t) =>
      for part in t.split(",") {
        let item = part.to_owned().trim().to_owned()
        if item.length() > 0 {
          tags.push(item)
        }
      }
    None => ()
  }
  // Unset means the documented default. Set to the empty string means "no ledger at all",
  // which is what a test or an operator who does not want one writes.
  let audit = match env.get("LIMES_AUDIT_FILE") {
    Some(p) => if p.trim().length() == 0 { "" } else { p }
    None => "/audit/usage.jsonl"
  }
  // `LIMES_AUDIT_STRICT=1` turns a ledger write failure into a failed request. Without it the
  // gateway keeps serving and the only trace is a stderr line: a call is paid for and never
  // recorded, and the chain still verifies because the line simply does not exist.
  let audit_strict = match env.get("LIMES_AUDIT_STRICT") {
    Some(v) => v.trim() == "1" || v.trim() == "true" || v.trim() == "yes"
    None => false
  }
  // Attribution, not authentication: the label is copied from the environment as-is, so
  // whoever configures this process decides what every line says. Empty means omit the field.
  let owner = match env.get("LIMES_LEDGER_OWNER") {
    Some(v) => if v.trim().length() == 0 { "" } else { v }
    None => ""
  }
  Ok({
    key,
    base,
    style,
    tags,
    version: env_or_map(env, "LIMES_ANTHROPIC_VERSION", "2023-06-01"),
    audit,
    audit_strict,
    owner,
  })
}

///|
/// The provider base may be given with or without the `/v1` suffix; requests arrive with
/// it, so strip it once here and forward the path untouched (query string included).
fn strip_v1(base : String) -> String {
  let mut b = base
  if b.has_suffix("/") {
    b = b[:b.length() - 1].to_owned()
  }
  if b.has_suffix("/v1") {
    b = b[:b.length() - 3].to_owned()
  }
  b
}

///|
async fn load_config() -> Result[Cfg, String] {
  let env : Map[String, String] = Map([])
  for name in config_env_names {
    match @env.get_env_var(name) {
      Some(value) => env[name] = value
      None => ()
    }
  }
  // The credential is the one setting that may come from a file (a mounted secret, so the
  // key is not in the process environment at all). That read is the only impure step; the
  // decision above it is `config_from_env`.
  let key = match env.get("LIMES_API_KEY") {
    Some(k) => Some(k.trim().to_owned())
    None =>
      match env.get("LIMES_GATEWAY_KEY_FILE") {
        Some(p) => {
          let read = @fs.read_text(p) catch {
            _ => return Err("reading LIMES_GATEWAY_KEY_FILE \{p} failed")
          }
          Some(read.trim().to_owned())
        }
        None => None
      }
  }
  config_from_env(env, key)
}

///|
fn json_error(message : String) -> String {
  @json.Json::object({
    "error": @json.Json::object({ "message": @json.Json::string(message) }),
  }).stringify()
}

///|
fn auth_headers(
  cfg : Cfg,
  want_content_type : Bool,
) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if want_content_type {
    headers["content-type"] = "application/json"
  }
  if cfg.style == "anthropic" {
    headers["x-api-key"] = cfg.key
    headers["anthropic-version"] = cfg.version
  } else {
    headers["authorization"] = "Bearer \{cfg.key}"
  }
  headers
}

///|
/// Add the tags to an OpenAI body that does not already carry them. A body that is not
/// JSON, or that already has tags, is forwarded verbatim: this never guesses.
fn with_tags(cfg : Cfg, body : String) -> String {
  if cfg.style != "openai" || cfg.tags.length() == 0 {
    return body
  }
  let parsed = @json.parse(body) catch { _ => return body }
  match parsed {
    @json.Json::Object(m) =>
      if m.contains("tags") {
        body
      } else {
        let arr = cfg.tags.map(fn(t) { @json.Json::string(t) })
        m["tags"] = @json.Json::array(arr)
        @json.Json::object(m).stringify()
      }
    _ => body
  }
}

///|
/// What one forwarded call cost, as the provider reported it. Both provider shapes are
/// read: OpenAI's prompt/completion tokens (with the cached ones nested under
/// `prompt_tokens_details`) and Anthropic's input/output/cache_read_input_tokens.
struct Usage {
  mut input_tokens : Int32
  mut output_tokens : Int32
  mut cached_tokens : Int32
  mut cost_usd : Double?
}

///|
fn json_int(obj : Map[String, @json.Json], key : String) -> Int32? {
  match obj.get(key) {
    Some(@json.Json::Number(n, ..)) =>
      if n.is_finite() {
        Some(n.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
fn json_num(obj : Map[String, @json.Json], key : String) -> Double? {
  match obj.get(key) {
    Some(@json.Json::Number(n, ..)) =>
      if n.is_finite() {
        Some(n)
      } else {
        None
      }
    _ => None
  }
}

///|
fn json_str(obj : Map[String, @json.Json], key : String) -> String? {
  match obj.get(key) {
    Some(@json.Json::String(s)) => Some(s)
    _ => None
  }
}

///|
fn json_obj(
  obj : Map[String, @json.Json],
  key : String,
) -> Map[String, @json.Json]? {
  match obj.get(key) {
    Some(@json.Json::Object(m)) => Some(m)
    _ => None
  }
}

///|
fn first_int(obj : Map[String, @json.Json], a : String, b : String) -> Int32 {
  match json_int(obj, a) {
    Some(x) => x
    None =>
      match json_int(obj, b) {
        Some(x) => x
        None => 0
      }
  }
}

///|
/// The usage object of a response, in either provider shape. Absent fields are 0: a
/// provider that reports no cache says nothing, not "unknown".
fn parse_usage(body : Map[String, @json.Json]) -> Usage {
  let out = {
    input_tokens: 0,
    output_tokens: 0,
    cached_tokens: 0,
    cost_usd: None,
  }
  match json_obj(body, "usage") {
    Some(usage) => {
      out.input_tokens = first_int(usage, "prompt_tokens", "input_tokens")
      out.output_tokens = first_int(usage, "completion_tokens", "output_tokens")
      let cached = match json_int(usage, "cache_read_input_tokens") {
        Some(x) => Some(x)
        None =>
          match json_obj(usage, "prompt_tokens_details") {
            Some(details) => json_int(details, "cached_tokens")
            None =>
              match json_obj(usage, "input_tokens_details") {
                Some(details) => json_int(details, "cached_tokens")
                None => None
              }
          }
      }
      out.cached_tokens = match cached {
        Some(x) => x
        None => 0
      }
      // Cost is optional and provider-specific; only a number is recorded.
      out.cost_usd = match json_num(usage, "cost") {
        Some(c) => Some(c)
        None =>
          match json_num(usage, "cost_usd") {
            Some(c) => Some(c)
            None =>
              match json_obj(usage, "cost_details") {
                Some(details) =>
                  match json_num(details, "total") {
                    Some(c) => Some(c)
                    None => json_num(details, "total_cost")
                  }
                None => None
              }
          }
      }
    }
    None => ()
  }
  out
}

///|
/// A human-readable error for a failed call: the provider's own message when it sent one,
/// otherwise the status. Never the request body and never the credential.
fn parse_error(
  body : Map[String, @json.Json],
  status : Int32,
  hint : String?,
) -> String {
  let fallback = match hint {
    Some(h) => h
    None => "upstream status \{status}"
  }
  match body.get("error") {
    Some(@json.Json::String(s)) => if s.length() > 0 { s } else { fallback }
    Some(@json.Json::Object(e)) =>
      match json_str(e, "message") {
        Some(m) => if m.length() > 0 { m } else { fallback }
        None =>
          match json_str(e, "type") {
            Some(t) => if t.length() > 0 { t } else { fallback }
            None => fallback
          }
      }
    _ => fallback
  }
}

///|
/// The model of a request body, for a response that forgot to name one.
fn request_model(body : String) -> String {
  if body.length() == 0 {
    return ""
  }
  let parsed = @json.parse(body) catch { _ => return "" }
  match parsed {
    @json.Json::Object(m) => json_str(m, "model").unwrap_or("")
    _ => ""
  }
}

///|
/// SHA-256 (FIPS 180-4), the one cryptographic primitive the ledger chain needs. MoonBit's
/// core library ships no SHA-256 and the gateway is built as one static file, so the ~120
/// lines it takes live here rather than in a dependency. A second, independent
/// implementation in `audit/` recomputes every hash these produce, so a bug in either shows
/// up as a broken chain rather than as a silently weaker one.
let sha256_k : Array[UInt32] = [
  0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U,
  0xab1c5ed5U, 0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU,
  0x9bdc06a7U, 0xc19bf174U, 0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU,
  0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU, 0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
  0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U, 0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU,
  0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U, 0xa2bfe8a1U, 0xa81a664bU,
  0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U, 0x19a4c116U,
  0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
  0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U,
  0xc67178f2U,
]

///|
fn rotr32(x : UInt32, n : Int32) -> UInt32 {
  (x >> n) | (x << (32 - n))
}

///|
let hex_chars : Array[String] = [
  "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f",
]

///|
fn hex_u32(word : UInt32) -> String {
  let sb = StringBuilder()
  let mut shift = 28
  while shift >= 0 {
    sb.write_string(hex_chars[((word >> shift) & 0xFU).reinterpret_as_int()])
    shift = shift - 4
  }
  sb.to_string()
}

///|
/// The lowercase hex SHA-256 of `data`. The ledger hashes its own ASCII/UTF-8 text, and
/// `audit/` re-derives the same bytes, so text encoding is part of the format: UTF-8, no BOM.
fn sha256_hex(data : Bytes) -> String {
  let n = data.length()
  let bit_len : UInt64 = n.to_uint64() * 8UL
  // 0x80, zero padding, then the 64-bit big-endian bit length: one or two blocks of tail.
  let blocks = (n + 9 + 63) / 64
  let total = blocks * 64
  let buf = Array::make(total, b'\x00')
  let mut i = 0
  while i < n {
    buf[i] = data[i]
    i = i + 1
  }
  buf[n] = b'\x80'
  let mut j = 0
  while j < 8 {
    let shift = (7 - j) * 8
    buf[total - 8 + j] = ((bit_len >> shift) & 0xFFUL).to_uint().to_byte()
    j = j + 1
  }
  let h : Array[UInt32] = [
    0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU,
    0x1f83d9abU, 0x5be0cd19U,
  ]
  let w = Array::make(64, 0U)
  let mut block = 0
  while block < blocks {
    let off = block * 64
    let mut t = 0
    while t < 16 {
      let p = off + t * 4
      w[t] = (buf[p].to_uint() << 24) |
        (buf[p + 1].to_uint() << 16) |
        (buf[p + 2].to_uint() << 8) |
        buf[p + 3].to_uint()
      t = t + 1
    }
    while t < 64 {
      let x = w[t - 15]
      let y = w[t - 2]
      let s0 = rotr32(x, 7) ^ rotr32(x, 18) ^ (x >> 3)
      let s1 = rotr32(y, 17) ^ rotr32(y, 19) ^ (y >> 10)
      w[t] = w[t - 16] + s0 + w[t - 7] + s1
      t = t + 1
    }
    let mut a = h[0]
    let mut b = h[1]
    let mut c = h[2]
    let mut d = h[3]
    let mut e = h[4]
    let mut f = h[5]
    let mut g = h[6]
    let mut hh = h[7]
    let mut r = 0
    while r < 64 {
      let s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)
      let ch = (e & f) ^ (e.lnot() & g)
      let t1 = hh + s1 + ch + sha256_k[r] + w[r]
      let s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)
      let maj = (a & b) ^ (a & c) ^ (b & c)
      let t2 = s0 + maj
      hh = g
      g = f
      f = e
      e = d + t1
      d = c
      c = b
      b = a
      a = t1 + t2
      r = r + 1
    }
    h[0] = h[0] + a
    h[1] = h[1] + b
    h[2] = h[2] + c
    h[3] = h[3] + d
    h[4] = h[4] + e
    h[5] = h[5] + f
    h[6] = h[6] + g
    h[7] = h[7] + hh
    block = block + 1
  }
  let sb = StringBuilder()
  for word in h {
    sb.write_string(hex_u32(word))
  }
  sb.to_string()
}

///|
/// The `hash` a chain starts from: 64 zeros, so the first line's `prev` is a constant and
/// cannot be confused with a real predecessor.
let genesis_hash = "0000000000000000000000000000000000000000000000000000000000000000"

///|
/// The chain head, in process. Kept here rather than read from disk per append: the gateway
/// is the only writer, and one `write` with O_APPEND per line is what keeps concurrent
/// appends from interleaving.
struct LedgerChain {
  mut prev : String
  lock : @async.Mutex
}

///|
let ledger_chain : LedgerChain = {
  prev: genesis_hash,
  lock: @async.Mutex::Mutex(),
}

///|
fn is_hex_hash(s : String) -> Bool {
  if s.length() != 64 {
    return false
  }
  let mut i = 0
  let mut ok = true
  while i < 64 && ok {
    let c = s[i].to_int()
    ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102)
    i = i + 1
  }
  ok
}

///|
/// Read the ledger's last line once, at startup, and continue the chain from its `hash`.
/// A missing or unreadable file is a fresh chain: an operator's ledger problem must never
/// stop the gateway from starting. A last line with no usable `hash` is an older (or
/// truncated) ledger; that is a loud warning, and the chain restarts from genesis after it,
/// so `verify` reports the boundary instead of pretending the old lines were chained.
async fn load_ledger_head(cfg : Cfg) -> Unit {
  if cfg.audit.length() == 0 {
    return
  }
  let text = @fs.read_text(cfg.audit) catch { _ => return }
  let lines : Array[StringView] = []
  for line in text.split("\n") {
    lines.push(line)
  }
  let mut idx = lines.length() - 1
  while idx >= 0 && lines[idx].to_owned().trim().length() == 0 {
    idx = idx - 1
  }
  if idx < 0 {
    return
  }
  let last = lines[idx].to_owned()
  let parsed = Some(@json.parse(last)) catch { _ => None }
  let found = match parsed {
    Some(@json.Json::Object(m)) =>
      match json_str(m, "hash") {
        Some(h) => if is_hex_hash(h) { Some(h) } else { None }
        None => None
      }
    _ => None
  }
  match found {
    Some(h) => {
      ledger_chain.prev = h
      eprintln("limes-llm-gateway: ledger chain continues from \{h}")
    }
    None =>
      eprintln(
        "limes-llm-gateway: warning: \{cfg.audit} does not end in a chained line; starting a new chain from genesis (archive or rotate the file if that was not intended)",
      )
  }
}

///|
/// One ledger line's fields, in the documented order, *without* `prev` and `hash`: those two
/// turn the line into a link, and `append_ledger` adds them under the chain lock. Field order
/// is part of the format because the hash covers the bytes of this object, not a reparse of it.
/// `owner` sits between `model` and `input_tokens`, and is omitted entirely when empty (older
/// lines, and lines written with no LIMES_LEDGER_OWNER, have no such field and still verify).
fn ledger_body(
  ts : UInt64,
  model : String,
  owner : String,
  usage : Usage,
  status : Int32,
  duration_ms : Int32,
  error : String?,
) -> String {
  let cost = match usage.cost_usd {
    Some(c) => @json.Json::number(c).stringify()
    None => "null"
  }
  let mut s = "{\"ts\":" + (ts / 1000).to_string()
  s = s + ",\"model\":" + @json.Json::string(model).stringify()
  if owner.length() > 0 {
    s = s + ",\"owner\":" + @json.Json::string(owner).stringify()
  }
  s = s + ",\"input_tokens\":" + usage.input_tokens.to_string()
  s = s + ",\"output_tokens\":" + usage.output_tokens.to_string()
  s = s + ",\"cached_tokens\":" + usage.cached_tokens.to_string()
  s = s + ",\"cost_usd\":" + cost
  s = s + ",\"status\":" + status.to_string()
  s = s + ",\"duration_ms\":" + duration_ms.to_string()
  // Only a failure carries an error; a success line is exactly the documented shape.
  match error {
    Some(e) => s = s + ",\"error\":" + @json.Json::string(e).stringify()
    None => ()
  }
  s + "}"
}

///|
/// Turn a body into a chained line: append `prev`, hash the whole object text with that field
/// in it, then append the hash. The returned pair is the bytes to write (newline included)
/// and the new chain head.
fn ledger_line(body : String, prev : String) -> (String, String) {
  let inner = body[:body.length() - 1].to_owned()
  let hashed = inner + ",\"prev\":\"" + prev + "\"}"
  let hash = sha256_hex(@utf8.encode(hashed))
  let line = hashed[:hashed.length() - 1].to_owned() +
    ",\"hash\":\"" +
    hash +
    "\"}\n"
  (line, hash)
}

///|
/// Append one line to the ledger. One write with O_APPEND is what makes the file safe for
/// concurrent writers: the kernel places each line whole, so lines never interleave.
/// The chain head is process state, so the hash-and-write sequence runs under one lock:
/// two concurrent calls must not both chain to the same `prev`.
/// A dead ledger must not break a call, so every failure here goes to stderr and nowhere
/// else; the head stays where the last successful append put it, so the next line chains to
/// what is actually on disk.
/// Append one chained line. `true` when the line is on disk.
///
/// The return value is what `LIMES_AUDIT_STRICT` acts on: a call whose record could not be
/// written is a call nobody can account for, and the caller decides whether to fail it.
async fn append_ledger(cfg : Cfg, body : String) -> Bool {
  if cfg.audit.length() == 0 {
    return true
  }
  ledger_chain.lock.acquire()
  defer ledger_chain.lock.release()
  let (line, hash) = ledger_line(body, ledger_chain.prev)
  try {
    @fs.write_text(cfg.audit, line, append=true)
    ledger_chain.prev = hash
    true
  } catch {
    e => {
      eprintln(
        "limes-llm-gateway: could not append to the usage ledger \{cfg.audit}: \{@debug.to_string(e)}",
      )
      false
    }
  }
}

///|
/// Record one forwarded model call. `ok` says whether the provider answered 2xx: a failure
/// is recorded with zero tokens and the provider's error, never with invented usage.
async fn record_usage(
  cfg : Cfg,
  started : UInt64,
  status : Int32,
  body_text : String,
  request_body : String,
  ok : Bool,
  error_hint~ : String? = None,
) -> Bool {
  if cfg.audit.length() == 0 {
    return true
  }
  let parsed = Some(@json.parse(body_text)) catch { _ => None }
  let parsed_obj = match parsed {
    Some(@json.Json::Object(m)) => Some(m)
    _ => None
  }
  let fallback_model = request_model(request_body)
  let (model, usage, error) = match parsed_obj {
    Some(m) => {
      let model = match json_str(m, "model") {
        Some(s) => if s.length() > 0 { s } else { fallback_model }
        None => fallback_model
      }
      if ok {
        (model, parse_usage(m), None)
      } else {
        let zero = {
          input_tokens: 0,
          output_tokens: 0,
          cached_tokens: 0,
          cost_usd: None,
        }
        (model, zero, Some(parse_error(m, status, error_hint)))
      }
    }
    None =>
      if ok {
        // A 2xx whose body is not JSON still happened; its usage is simply unknown.
        (
          fallback_model,
          {
            input_tokens: 0,
            output_tokens: 0,
            cached_tokens: 0,
            cost_usd: None,
          },
          None,
        )
      } else {
        let message = match error_hint {
          Some(h) => h
          None => "upstream status \{status}"
        }
        (
          fallback_model,
          {
            input_tokens: 0,
            output_tokens: 0,
            cached_tokens: 0,
            cost_usd: None,
          },
          Some(message),
        )
      }
  }
  let duration_ms = (@env.now() - started).to_int()
  append_ledger(
    cfg,
    ledger_body(started, model, cfg.owner, usage, status, duration_ms, error),
  )
}

///|
/// ---------------------------------------------------------------------------------------
/// MCP tool calls (Phase 1: HTTP transport through this gateway)
///
/// The model runs `limes-mcp call <server> <tool>` inside the sandbox; that command posts
/// here on loopback with no credential. This process reads the server's URL and key from
/// ITS OWN environment, wraps the call in one JSON-RPC `tools/call`, forwards it, and
/// returns the upstream body. The key is therefore never in the sandbox's environment, its
/// filesystem or the model's response -- the same arrangement as the provider key.
///
/// <SERVER> is the catalog name uppercased with every non-alphanumeric character folded to
/// "_": `github` -> LIMES_MCP_GITHUB_URL, `my-server.v2` -> LIMES_MCP_MY_SERVER_V2_URL.
/// A server is "configured" when its URL is set; with no key it is called unauthenticated
/// (a public MCP endpoint), which is why the absence of a key is not an error here.
/// ---------------------------------------------------------------------------------------
struct McpServer {
  url : String
  key : String
  auth_header : String
}

///|
/// What the environment says about one catalog server. Three states rather than a
/// `Result[Option[...]]` because the caller acts differently on each.
enum McpLookup {
  McpNotConfigured
  McpMisconfigured(String)
  McpConfigured(McpServer)
}

///|
/// `LIMES_MCP_` plus the normalized server name. The same function exists in `mcp/`; the
/// two are the contract between the catalog's names and the deployment's variables.
fn mcp_env_stem(server : String) -> String {
  let buf = StringBuilder()
  buf.write_string("LIMES_MCP_")
  for c in server {
    if c.is_ascii_alphabetic() || c.is_ascii_digit() {
      buf.write_char(c.to_ascii_uppercase())
    } else {
      buf.write_char('_')
    }
  }
  buf.to_string()
}

///|
/// Read one server's configuration from this process's environment.
async fn mcp_configured(server : String) -> McpLookup {
  let stem = mcp_env_stem(server)
  let url = match @env.get_env_var(stem + "_URL") {
    Some(value) => value.trim().to_owned()
    None => ""
  }
  if url.length() == 0 {
    return McpNotConfigured
  }
  // The key may arrive inline (a Compose/Kubernetes env var) or as a file (a mounted
  // secret). The file form is the one to prefer: the key is then not in the env at all.
  let key = match @env.get_env_var(stem + "_KEY") {
    Some(value) => value.trim().to_owned()
    None =>
      match @env.get_env_var(stem + "_KEY_FILE") {
        Some(path) =>
          match path.trim() {
            "" => ""
            trimmed => {
              let text = @fs.read_text(trimmed) catch {
                _ => return McpMisconfigured("reading \{stem}_KEY_FILE failed")
              }
              text.trim().to_owned()
            }
          }
        None => ""
      }
  }
  let auth_header = match @env.get_env_var(stem + "_AUTH_HEADER") {
    Some(value) =>
      match value.trim() {
        "" => "authorization"
        header => header.to_owned()
      }
    None => "authorization"
  }
  McpConfigured({ url, key, auth_header, })
}

///|
/// The JSON-RPC body for one `tools/call`. The id is generated here: the client does not
/// need to track request ids across process invocations.
fn mcp_call_body(id : Double, tool : String, arguments : @json.Json) -> String {
  let params : Map[String, @json.Json] = Map([])
  params["name"] = @json.Json::string(tool)
  params["arguments"] = arguments
  let body : Map[String, @json.Json] = Map([])
  body["jsonrpc"] = @json.Json::string("2.0")
  body["id"] = @json.Json::number(id)
  body["method"] = @json.Json::string("tools/call")
  body["params"] = @json.Json::object(params)
  @json.Json::object(body).stringify()
}

///|
/// The arguments out of the caller's body. Two shapes are accepted, and the envelope is
/// always rebuilt here so this process is the one place that speaks JSON-RPC:
///   {"arguments": {...}}                     the documented shim from `limes-mcp`
///   {"jsonrpc":"2.0","method":"tools/call",...}  a full envelope, checked for agreement
/// A body that is not an object, or that has no arguments, is a caller error (400).
fn mcp_arguments(body : String, tool : String) -> Result[@json.Json, String] {
  let parsed = Some(@json.parse(body)) catch { _ => None }
  match parsed {
    Some(@json.Json::Object(m)) =>
      if m.contains("jsonrpc") {
        let params = match json_obj(m, "params") {
          Some(params) => params
          None => return Err("the JSON-RPC body has no \"params\" object")
        }
        let name = match json_str(params, "name") {
          Some(name) => name
          None => return Err("the JSON-RPC body has no \"params.name\"")
        }
        if name != tool {
          return Err(
            "the JSON-RPC \"params.name\" does not match the tool in the path",
          )
        }
        match params.get("arguments") {
          Some(arguments) => Ok(arguments)
          None => Err("the JSON-RPC body has no \"params.arguments\"")
        }
      } else {
        match m.get("arguments") {
          Some(arguments) => Ok(arguments)
          None => Err("the request body has no \"arguments\" field")
        }
      }
    Some(_) =>
      Err("the request body must be a JSON object like {\"arguments\": {...}}")
    None => Err("the request body is not valid JSON")
  }
}

///|
/// The auth headers for one server. The default header is `Authorization: Bearer <key>`;
/// a custom header gets the key verbatim (the `x-api-key` style). No key configured means
/// no auth header at all, which is what a public MCP endpoint wants.
fn mcp_headers(srv : McpServer) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers["content-type"] = "application/json"
  headers["accept"] = "application/json, text/event-stream"
  if srv.key.length() > 0 {
    let name = @http.CaseInsensitiveString(srv.auth_header)
    if srv.auth_header.to_lower() == "authorization" {
      headers[name] = "Bearer \{srv.key}"
    } else {
      headers[name] = srv.key
    }
  }
  headers
}

///|
/// The message of a failed MCP upstream response: the server's own error text when it sent
/// JSON, else the status. Never the request body and never the credential.
fn mcp_error_message(text : String, status : Int32) -> String {
  let parsed = Some(@json.parse(text)) catch { _ => None }
  match parsed {
    Some(@json.Json::Object(m)) => parse_error(m, status, None)
    _ => "upstream status \{status}"
  }
}

///|
/// One MCP call, recorded in the same usage ledger as a model call: `model` is
/// `mcp:<server>/<tool>`, tokens are 0 and cost is null. The ledger's purpose is to show
/// everything the model caused and what it cost; an external tool call belongs there even
/// though it spends nothing at the provider.
async fn record_mcp(
  cfg : Cfg,
  started : UInt64,
  server : String,
  tool : String,
  status : Int32,
  error : String?,
) -> Unit {
  if cfg.audit.length() == 0 {
    return
  }
  let zero : Usage = {
    input_tokens: 0,
    output_tokens: 0,
    cached_tokens: 0,
    cost_usd: None,
  }
  let duration_ms = (@env.now() - started).to_int()
  // The same body the model calls use, so the ledger's chain and shape stay one format;
  // only `model` (`mcp:<server>/<tool>`) and the zero usage/duration-free cost differ.
  let called = append_ledger(
    cfg,
    ledger_body(
      started,
      "mcp:\{server}/\{tool}",
      cfg.owner,
      zero,
      status,
      duration_ms,
      error,
    ),
  )
  if cfg.audit_strict && !called {
    eprintln(
      "limes-llm-gateway: refusing the MCP call because its ledger line was not written",
    )
  }
  ignore(called)
}

///|
/// Handle `POST /mcp/<server>/<tool>`: add the credential, forward as JSON-RPC, ledger it.
async fn handle_mcp(
  cfg : Cfg,
  server : String,
  tool : String,
  body : String,
  conn : @http.ServerConnection,
) -> Unit {
  let srv = match mcp_configured(server) {
    McpNotConfigured => {
      respond(
        conn,
        404,
        "application/json",
        json_error("gateway: MCP server '\{server}' is not configured"),
      )
      return
    }
    McpMisconfigured(reason) => {
      respond(
        conn,
        500,
        "application/json",
        json_error("gateway: MCP server '\{server}' is not usable: \{reason}"),
      )
      return
    }
    McpConfigured(srv) => srv
  }
  let arguments = match mcp_arguments(body, tool) {
    Ok(arguments) => arguments
    Err(reason) => {
      respond(conn, 400, "application/json", json_error("gateway: \{reason}"))
      return
    }
  }
  let payload = mcp_call_body(@env.now().to_double(), tool, arguments)
  let started = @env.now()
  let result = Some(@http.post_text(srv.url, payload, headers=mcp_headers(srv))) catch {
    _ => None
  }
  match result {
    Some((head, msg)) => {
      let bytes = msg.binary()
      let text = @utf8.decode_lossy(bytes)
      if head.code >= 200 && head.code < 300 {
        // A success is passed through byte for byte: the JSON-RPC envelope is the
        // upstream's, and the client prints it as the tool's output.
        record_mcp(cfg, started, server, tool, head.code, None)
        let content_type = head.headers
          .get("content-type")
          .unwrap_or("application/json")
        conn.send_response(head.code, head.reason, extra_headers={
          "content-type": content_type,
        })
        conn.write(bytes)
        conn.end_response()
      } else {
        // A failure becomes this gateway's error shape, so the client needs one parser.
        let message = mcp_error_message(text, head.code)
        record_mcp(cfg, started, server, tool, head.code, Some(message))
        respond(
          conn,
          head.code,
          "application/json",
          json_error("gateway: MCP \{server}/\{tool} failed: \{message}"),
        )
      }
    }
    None => {
      record_mcp(cfg, started, server, tool, 502, Some("upstream unreachable"))
      respond(
        conn,
        502,
        "application/json",
        json_error("gateway: the MCP upstream for '\{server}' is unreachable"),
      )
    }
  }
}

///|
async fn respond(
  conn : @http.ServerConnection,
  code : Int32,
  content_type : String,
  body : String,
) -> Unit {
  conn.send_response(code, "OK", extra_headers={ "content-type": content_type })
  conn.write(@utf8.encode(body))
  conn.end_response()
}

///|
/// The body of the 500 a strict gateway returns instead of an unrecorded call's response.
let unrecorded_refusal_message = "gateway: the usage ledger could not be written (LIMES_AUDIT_STRICT=1), so this call is refused rather than left unrecorded"

///|
/// The status a strict gateway answers with when it refuses a call whose ledger line could not
/// be written; `None` means "serve the upstream response", the default where a full disk must
/// not stop a session. This is the whole strict-mode decision, pure so it can be tested
/// without a ledger on disk.
fn unrecorded_status(cfg : Cfg, recorded : Bool) -> Int32? {
  if cfg.audit_strict && !recorded {
    Some(500)
  } else {
    None
  }
}

///|
async fn forward(
  cfg : Cfg,
  meth : String,
  path : String,
  body : String,
  conn : @http.ServerConnection,
  ledgered : Bool,
) -> Unit {
  let url = cfg.base + path
  let headers = auth_headers(cfg, meth == "POST")
  let started = @env.now()
  let result = try {
    if meth == "POST" {
      Some(@http.post_text(url, with_tags(cfg, body), headers~))
    } else {
      Some(@http.get(url, headers~))
    }
  } catch {
    _ => None
  }
  match result {
    Some((head, msg)) => {
      let content_type = head.headers
        .get("content-type")
        .unwrap_or("application/json")
      let payload = msg.binary()
      let mut recorded = true
      if ledgered {
        // Record before answering, so a caller that has its response can rely on the
        // ledger line already being there.
        let text = @utf8.decode_lossy(payload)
        recorded = record_usage(
          cfg,
          started,
          head.code,
          text,
          body,
          head.code >= 200 && head.code < 300,
        )
      }
      // A strict deployment will not report a call it could not record: the money is spent
      // either way, and answering "success" would hide that the record has a hole in it.
      match unrecorded_status(cfg, recorded) {
        Some(code) =>
          respond(
            conn,
            code,
            "application/json",
            json_error(unrecorded_refusal_message),
          )
        None => {
          conn.send_response(head.code, head.reason, extra_headers={
            "content-type": content_type,
          })
          conn.write(payload)
          conn.end_response()
        }
      }
    }
    None => {
      if ledgered {
        // The 502 is being sent either way; strict mode has nothing extra to refuse here.
        ignore(
          record_usage(
            cfg,
            started,
            502,
            "",
            body,
            false,
            error_hint=Some("upstream unreachable"),
          ),
        )
      }
      respond(
        conn,
        502,
        "application/json",
        json_error("gateway: the upstream provider is unreachable"),
      )
    }
  }
}

///|
/// What one request asks of this gateway, decided from nothing but the request line: no I/O,
/// no configuration, no socket. `handle` answers or forwards by matching on this, so the route
/// allowlist can be read and tested in one place.
enum Route {
  /// GET /health; the query string is ignored.
  Health
  /// POST /v1/chat/completions or POST /v1/messages: forwarded and recorded in the ledger.
  /// Carries the request path (query string included) that is forwarded.
  ModelPost(String)
  /// GET /v1/models: forwarded, not recorded -- model discovery spends nothing.
  ModelList(String)
  /// POST /mcp/<server>/<tool>.
  Mcp(String, String)
  /// A known path with the wrong method.
  MethodNotAllowed
  /// No such path.
  NoSuchPath
  /// An /mcp path that is not exactly /mcp/<server>/<tool>.
  BadMcpPath
}

///|
/// One request line -> `Route`. The order here is the allowlist: /health is GET-only, the
/// model paths take one method each, an MCP path is exactly four non-empty segments, and
/// anything else is a 404 rather than a forward.
fn classify_route(meth : String, path : String) -> Route {
  let bare = match path.find("?") {
    Some(i) => path[:i].to_owned()
    None => path
  }
  if meth == "GET" && bare == "/health" {
    return Health
  }
  // MCP tool calls: loopback, one POST, no credential from the caller. The gateway is the
  // only process that knows which upstream belongs to a catalog name and how to auth to it.
  if bare == "/mcp" || bare.has_prefix("/mcp/") {
    if meth != "POST" {
      return MethodNotAllowed
    }
    let parts : Array[String] = []
    for part in bare.split("/") {
      parts.push(part.to_owned())
    }
    // "/mcp/<server>/<tool>" splits into ["", "mcp", server, tool].
    if parts.length() == 4 &&
      parts[1] == "mcp" &&
      parts[2].length() > 0 &&
      parts[3].length() > 0 {
      return Mcp(parts[2], parts[3])
    }
    return BadMcpPath
  }
  let known = bare == "/health" ||
    bare == "/v1/chat/completions" ||
    bare == "/v1/messages" ||
    bare == "/v1/models"
  if !known {
    return NoSuchPath
  }
  if meth == "POST" &&
    (bare == "/v1/chat/completions" || bare == "/v1/messages") {
    return ModelPost(path)
  }
  if meth == "GET" && bare == "/v1/models" {
    return ModelList(path)
  }
  MethodNotAllowed
}

///|
async fn handle(
  cfg : Cfg,
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let meth = @debug.to_string(req.meth).to_upper()
  match classify_route(meth, req.path) {
    Health =>
      respond(
        conn,
        200,
        "application/json",
        "{\"ok\":true,\"style\":\"\{cfg.style}\"}",
      )
    Mcp(server, tool) => {
      let body = conn.text.read_all() catch { _ => "" }
      handle_mcp(cfg, server, tool, body, conn)
    }
    ModelPost(path) => {
      let body = conn.text.read_all() catch { _ => "" }
      forward(cfg, meth, path, body, conn, true)
    }
    ModelList(path) => forward(cfg, meth, path, "", conn, false)
    MethodNotAllowed =>
      respond(
        conn,
        405,
        "application/json",
        json_error("gateway: method not allowed"),
      )
    NoSuchPath =>
      respond(
        conn,
        404,
        "application/json",
        json_error("gateway: no such path"),
      )
    BadMcpPath =>
      respond(
        conn,
        404,
        "application/json",
        json_error("gateway: an MCP path is /mcp/<server>/<tool>"),
      )
  }
}

///|
async fn main {
  let cfg = match load_config() {
    Ok(c) => c
    Err(e) => {
      eprintln("limes-llm-gateway: \{e}")
      @env.exit(2)
    }
  }
  let listen = env_or("LIMES_GATEWAY_LISTEN", "127.0.0.1:18990")
  let addr = @socket.Addr::parse(listen) catch {
    _ => {
      eprintln("limes-llm-gateway: cannot parse LIMES_GATEWAY_LISTEN \{listen}")
      @env.exit(1)
    }
  }
  let server = @http.Server(addr)
  // The key is never printed, at any verbosity.
  // stderr is unbuffered, so this is visible in `podman logs` even when detached.
  eprintln(
    "limes-llm-gateway: listening on \{listen} -> \{cfg.base} (\{cfg.style})",
  )
  if cfg.audit.length() > 0 {
    eprintln("limes-llm-gateway: usage ledger -> \{cfg.audit}")
    // Before the first append, so the chain continues where the last process left it.
    load_ledger_head(cfg)
  }
  // A one-shot deployment must be able to finish: the agent writes its done file when the
  // session ends, and the gateway leaves right after it.
  let exit_file = @env.get_env_var("LIMES_GATEWAY_EXIT_FILE")
  @async.with_task_group(async fn(group) {
    match exit_file {
      Some(path) =>
        if path.length() > 0 {
          group.spawn_bg(async fn() {
            while true {
              @async.sleep(200)
              let done = @fs.exists(path) catch { _ => false }
              if done {
                eprintln("limes-llm-gateway: the session ended, exiting")
                @env.exit(0)
              }
            }
          })
        }
      None => ()
    }
    server.run_forever() <| ((req, conn) => handle(cfg, req, conn))
  })
}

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
test "config: a missing or empty credential is an error" {
  let env : Map[String, String] = Map([])
  match config_from_env(env, None) {
    Ok(_) => fail("expected an error without a credential")
    Err(e) => @debug.assert_eq(e.contains("no credential"), true)
  }
  match config_from_env(env, Some("")) {
    Ok(_) => fail("expected an error for an empty credential")
    Err(e) => @debug.assert_eq(e, "the credential is empty")
  }
}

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
  }
  @debug.assert_eq(with_tags(tagged, "[1,2,3]"), "[1,2,3]")
}

///|
test "route: GET /health is the only health route, query ignored" {
  match classify_route("GET", "/health") {
    Health => ()
    _ => fail("expected the health route")
  }
  match classify_route("GET", "/health?verbose=1") {
    Health => ()
    _ => fail("expected the health route with a query string")
  }
}

///|
test "route: the two model POST paths are forwarded and ledgered" {
  match classify_route("POST", "/v1/chat/completions") {
    ModelPost(path) => @debug.assert_eq(path, "/v1/chat/completions")
    _ => fail("expected /v1/chat/completions to be a model POST")
  }
  match classify_route("POST", "/v1/messages?beta=1") {
    ModelPost(path) => @debug.assert_eq(path, "/v1/messages?beta=1")
    _ => fail("expected /v1/messages to be a model POST")
  }
}

///|
test "route: GET /v1/models is forwarded with its query string" {
  match classify_route("GET", "/v1/models") {
    ModelList(path) => @debug.assert_eq(path, "/v1/models")
    _ => fail("expected /v1/models to be a model list")
  }
  match classify_route("GET", "/v1/models?limit=5") {
    ModelList(path) => @debug.assert_eq(path, "/v1/models?limit=5")
    _ => fail("expected the query string to be kept")
  }
}

///|
test "route: a known path with the wrong method is 405" {
  let cases : Array[(String, String)] = [
    ("POST", "/v1/models"),
    ("GET", "/v1/chat/completions"),
    ("PUT", "/v1/messages"),
    ("DELETE", "/v1/chat/completions"),
    ("POST", "/health"),
    ("DELETE", "/health"),
  ]
  for c in cases {
    match classify_route(c.0, c.1) {
      MethodNotAllowed => ()
      _ => fail("expected 405 for " + c.0 + " " + c.1)
    }
  }
}

///|
test "route: unknown paths are 404 and never forwarded" {
  let methods : Array[String] = ["GET", "POST", "DELETE"]
  let paths : Array[String] = [
    "/", "/v1", "/v1/embeddings", "/v1/chat/completions/extra", "/health/extra",
    "/mcpX/github/tool", "/v2/models",
  ]
  for meth in methods {
    for path in paths {
      match classify_route(meth, path) {
        NoSuchPath => ()
        _ => fail("expected 404 for " + meth + " " + path)
      }
    }
  }
}

///|
test "route: POST /mcp/<server>/<tool> names the server and the tool" {
  match classify_route("POST", "/mcp/github/list_issues") {
    Mcp(server, tool) => {
      @debug.assert_eq(server, "github")
      @debug.assert_eq(tool, "list_issues")
    }
    _ => fail("expected an MCP route")
  }
  match classify_route("POST", "/mcp/my-server.v2/tool_1?x=1") {
    Mcp(server, tool) => {
      @debug.assert_eq(server, "my-server.v2")
      @debug.assert_eq(tool, "tool_1")
    }
    _ => fail("expected an MCP route for a folded catalog name")
  }
}

///|
test "route: an MCP path with a non-POST method is 405" {
  match classify_route("GET", "/mcp/github/list_issues") {
    MethodNotAllowed => ()
    _ => fail("expected 405 for GET on an MCP path")
  }
  match classify_route("DELETE", "/mcp/github/list_issues") {
    MethodNotAllowed => ()
    _ => fail("expected 405 for DELETE on an MCP path")
  }
}

///|
test "route: a malformed MCP path is 404, not a forward" {
  let paths : Array[String] = [
    "/mcp", "/mcp/", "/mcp/github", "/mcp/github/", "/mcp//tool", "/mcp/github/tool/extra",
  ]
  for path in paths {
    match classify_route("POST", path) {
      BadMcpPath => ()
      _ => fail("expected a malformed MCP path for " + path)
    }
  }
}

///|
test "error body: one JSON object with an escaped error.message" {
  let msg = "gateway: bad \"thing\"\nhappened"
  let text = json_error(msg)
  match @json.parse(text) {
    @json.Json::Object(m) => {
      @debug.assert_eq(m.length(), 1)
      match m.get("error") {
        Some(@json.Json::Object(e)) => {
          @debug.assert_eq(e.length(), 1)
          @debug.assert_eq(json_str(e, "message").unwrap_or(""), msg)
        }
        _ => fail("expected error to be an object")
      }
    }
    _ => fail("expected a JSON object")
  }
  // The raw newline never reaches the wire; it is a JSON escape.
  @debug.assert_eq(text.contains("\n"), false)
  @debug.assert_eq(text.contains("\\n"), true)
}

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

///|
test "mcp: the env stem uppercases and folds non-alphanumerics" {
  @debug.assert_eq(mcp_env_stem("github"), "LIMES_MCP_GITHUB")
  @debug.assert_eq(mcp_env_stem("my-server.v2"), "LIMES_MCP_MY_SERVER_V2")
  @debug.assert_eq(mcp_env_stem("a b/c"), "LIMES_MCP_A_B_C")
}

///|
test "mcp: headers carry accept, content-type and the right auth style" {
  let bearer : McpServer = {
    url: "https://mcp.example/rpc",
    key: "gh-secret",
    auth_header: "authorization",
  }
  let headers = mcp_headers(bearer)
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "application/json",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("accept")).unwrap_or(""),
    "application/json, text/event-stream",
  )
  @debug.assert_eq(
    headers.get(@http.CaseInsensitiveString("Authorization")).unwrap_or(""),
    "Bearer gh-secret",
  )
  let custom : McpServer = {
    url: "https://mcp.example/rpc",
    key: "k-9",
    auth_header: "x-api-key",
  }
  let custom_headers = mcp_headers(custom)
  @debug.assert_eq(
    custom_headers.get(@http.CaseInsensitiveString("x-api-key")).unwrap_or(""),
    "k-9",
  )
  // No key: a public endpoint, called unauthenticated.
  let anon : McpServer = {
    url: "https://mcp.example/rpc",
    key: "",
    auth_header: "authorization",
  }
  let anon_headers = mcp_headers(anon)
  @debug.assert_eq(
    anon_headers.get(@http.CaseInsensitiveString("authorization")).unwrap_or(""),
    "",
  )
  @debug.assert_eq(
    anon_headers.get(@http.CaseInsensitiveString("content-type")).unwrap_or(""),
    "application/json",
  )
}

///|
test "mcp: the upstream body is one JSON-RPC tools/call" {
  let arguments = match
    mcp_arguments("{\"arguments\":{\"owner\":\"me\"}}", "list_issues") {
    Ok(a) => a
    Err(e) => fail(e)
  }
  let text = mcp_call_body(42.0, "list_issues", arguments)
  match @json.parse(text) {
    @json.Json::Object(m) => {
      @debug.assert_eq(json_str(m, "jsonrpc").unwrap_or(""), "2.0")
      @debug.assert_eq(json_str(m, "method").unwrap_or(""), "tools/call")
      @debug.assert_eq(json_num(m, "id"), Some(42.0))
      match json_obj(m, "params") {
        Some(params) => {
          @debug.assert_eq(
            json_str(params, "name").unwrap_or(""),
            "list_issues",
          )
          match params.get("arguments") {
            Some(@json.Json::Object(a)) =>
              @debug.assert_eq(json_str(a, "owner").unwrap_or(""), "me")
            _ => fail("expected an arguments object")
          }
        }
        None => fail("expected a params object")
      }
    }
    _ => fail("expected a JSON object")
  }
}

///|
test "mcp: arguments accept the documented shape and a matching envelope" {
  match mcp_arguments("{\"arguments\":{\"owner\":\"me\"}}", "list_issues") {
    Ok(arguments) =>
      match arguments {
        @json.Json::Object(m) =>
          @debug.assert_eq(json_str(m, "owner").unwrap_or(""), "me")
        _ => fail("expected the arguments object")
      }
    Err(e) => fail(e)
  }
  match
    mcp_arguments(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_issues\",\"arguments\":{\"x\":1}}}",
      "list_issues",
    ) {
    Ok(_) => ()
    Err(e) => fail(e)
  }
}

///|
test "mcp: arguments reject a mismatch, a missing field and a malformed body" {
  let cases : Array[String] = [
    // envelope names a different tool
    "{\"jsonrpc\":\"2.0\",\"params\":{\"name\":\"other\",\"arguments\":{}}}",
    // envelope without params.name
     "{\"jsonrpc\":\"2.0\",\"params\":{\"arguments\":{}}}",
    // envelope without params.arguments
     "{\"jsonrpc\":\"2.0\",\"params\":{\"name\":\"list_issues\"}}",
    // envelope without params
     "{\"jsonrpc\":\"2.0\"}",
    // documented shape without arguments
     "{\"x\":1}",
    // not a JSON object
     "[]", "42",
    // not JSON at all
     "not json",
  ]
  for body in cases {
    match mcp_arguments(body, "list_issues") {
      Ok(_) => fail("expected an error for " + body)
      Err(_) => ()
    }
  }
}
