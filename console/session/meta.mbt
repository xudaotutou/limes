///|
/// `meta.json`: the counters and status of a session.
///
/// The field names are the ones the host has always written, so old sessions keep
/// reading correctly. Every field is optional on read: a session interrupted mid-write,
/// or written by an older version, yields a `Meta` with defaults rather than an error.
#derive(Eq, Debug)
pub(all) struct Meta {
  /// The session id. Empty when `meta.json` is missing, unreadable, or has no id.
  session : String
  /// The task the session was asked to do.
  task : String
  /// Turns that have completed.
  turns : UInt64
  /// Cumulative prompt tokens over the session's life.
  in_tokens : UInt64
  /// Cumulative completion tokens over the session's life.
  out_tokens : UInt64
  /// Cumulative cached prompt tokens, when the provider reports them.
  cached_tokens : UInt64
  /// Cumulative cost in US dollars.
  cost_usd : Double
  /// `running`, `done`, `failed`, `cancelled`, `interrupted`, or `unknown` when absent.
  status : String
  /// When the session first started (`epoch:<secs>` today).
  started : String
  /// When it reached a terminal status, if it has.
  finished : String?
  /// The model's closing summary, when it gave one.
  summary : String?
  /// Which harness (agent loop) ran the session; `None` for records written before the
  /// harness set existed, and for anything that is not a host-written record.
  harness : String?
  /// The digest of that harness's component bytes. Recorded is not pinned.
  component_sha256 : String?
}

///|
pub impl Default for Meta with fn default() {
  {
    session: "",
    task: "",
    turns: 0UL,
    in_tokens: 0UL,
    out_tokens: 0UL,
    cached_tokens: 0UL,
    cost_usd: 0.0,
    status: "unknown",
    started: "",
    finished: None,
    summary: None,
    harness: None,
    component_sha256: None,
  }
}

///|
/// The defaults a missing or malformed `meta.json` produces (Rust `Meta::default`).
pub fn Meta::new() -> Meta {
  Default::default()
}

///|
/// Read `dir/meta.json`, falling back to the defaults for anything missing or malformed.
/// Never fails.
pub fn Meta::load(dir : String) -> Meta {
  match read_text_strict(join_path(dir, "meta.json")) {
    Some(text) => Meta::parse(text)
    None => Meta::new()
  }
}

///|
/// Parse the contents of a `meta.json`, tolerating missing fields and malformed JSON.
pub fn Meta::parse(text : String) -> Meta {
  match parse_json(text) {
    Some(parsed) => Meta::from_json(parsed)
    None => Meta::new()
  }
}

///|
/// Build a `Meta` from an already-parsed JSON value. Missing and mistyped fields take
/// their defaults; a non-object value is all defaults.
pub fn Meta::from_json(value : @json.Json) -> Meta {
  let defaults = Meta::new()
  let cost_usd = match json_f64(json_field(value, "cost_usd")) {
    Some(number) => number
    None => 0.0
  }
  {
    session: json_string_field(value, "session").unwrap_or(defaults.session),
    task: json_string_field(value, "task").unwrap_or(defaults.task),
    turns: json_u64(json_field(value, "turns")).unwrap_or(0UL),
    in_tokens: json_u64(json_field(value, "in_tokens")).unwrap_or(0UL),
    out_tokens: json_u64(json_field(value, "out_tokens")).unwrap_or(0UL),
    cached_tokens: json_u64(json_field(value, "cached_tokens")).unwrap_or(0UL),
    cost_usd,
    status: json_string_field(value, "status").unwrap_or(defaults.status),
    started: json_string_field(value, "started").unwrap_or(defaults.started),
    finished: json_string_field(value, "finished"),
    summary: json_string_field(value, "summary"),
    harness: json_string_field(value, "harness"),
    component_sha256: json_string_field(value, "component_sha256"),
  }
}

///|
/// The session is live: the host has not reached a terminal status yet.
pub fn Meta::is_running(self : Meta) -> Bool {
  self.status == "running"
}

///|
/// The session has ended, cleanly or not.
pub fn Meta::is_terminal(self : Meta) -> Bool {
  self.status == "done" ||
  self.status == "failed" ||
  self.status == "cancelled" ||
  self.status == "interrupted"
}
