///|
/// Read-only durable facts over the host-owned journal and checkpoint.
///
/// The host (`crates/host/src/journal.rs`) is the only writer of
/// `<home>/sessions/<id>/journal.jsonl` and `<home>/sessions/<id>/checkpoints/latest.json`;
/// this module only reads those bytes and reports what they record. It never writes,
/// repairs, replays, resumes or recommends: an unfinished operation stays **unknown**, a
/// checkpoint that does not verify stays **stale**/`invalid` with the factual reason, and
/// a torn or malformed journal line is a warning, not a failure of the whole read.
///
/// Format (mirrors `journal.rs`):
///
/// - each non-empty `journal.jsonl` line is one event object with `ts`, `seq`, `kind`,
///   `data`, `prev`, `hash` and (since schema v1) `v`; the hash is SHA-256 over the raw
///   line body before `,"hash":"`, and lines are chained from the 64-zero genesis hash
///   with `seq` starting at 1;
/// - `checkpoints/latest.json` records `journalSeq`, `transcriptSha256`, and optionally
///   `transcriptBytes`, `writtenAt`, `resumeCount`, `pendingCalls`, `waitingTasks`,
///   `inboxOffset`;
/// - `memory/transcript.json` is the model-owned file the checkpoint digest covers; a
///   missing or unreadable transcript is compared as the empty string, exactly as the
///   host's `verify_checkpoint` does (`read_to_string(...).unwrap_or_default()`).
///
/// Projection limits (documented on the public read): at most
/// [`MAX_RETURNED_EVENTS`] events are returned in `events` (the newest ones, oldest
/// first); `summary.event_count` counts every valid event and `events_truncated` says
/// whether the array was bounded. `summary` and `checkpoint` always derive from the whole
/// journal. Raw event objects are returned as read (`ts`/`seq`/`kind`/`data`/`prev`/
/// `hash`/`v` unchanged, number spelling preserved).

///|
/// The journal file name inside a session directory (`crates/host/src/journal.rs`).
pub const JOURNAL_FILE : String = "journal.jsonl"

///|
/// The checkpoint file, relative to the session directory.
pub const CHECKPOINT_FILE : String = "checkpoints/latest.json"

///|
/// The schema version this reader knows; a line with a different `v` is still read as
/// written and reported with a warning.
pub const JOURNAL_SCHEMA_VERSION : UInt64 = 1UL

///|
/// The default bound on `events` in the API response: the newest 200 valid events. The
/// summary and checkpoint are always computed over every valid event.
pub const MAX_RETURNED_EVENTS : Int32 = 200

///|
/// The first `prev` in the host's chain: sixty-four zeros (`GENESIS` in `exec_log.rs`).
const GENESIS_HASH : String = "0000000000000000000000000000000000000000000000000000000000000000"

///|
/// The Unicode White_Space set, matching Rust's `str::trim` (the host skips blank lines
/// with `line.trim().is_empty()`; MoonBit's default `trim()` is ASCII-only).
const WHITESPACE : String = "\t\n\u{000B}\u{000C}\r \u{0085}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}"

///|
/// One started operation whose call id has no matching finished record, in event order.
/// A `task.*` start is also resolved by a `task.finished` carrying its `task_id` (the
/// durable link between the spawn call and the finished task).
pub(all) struct UnknownStartFacts {
  kind : String
  call_id : String
  task_id : UInt64?
  /// The event's `data.label`, truncated to 200 characters when present (as the host's
  /// checkpoint facts do).
  label : String?
}

///|
/// Counts of `task.wait` events by state, plus the total (states other than the five
/// named ones are included in `total` only, like the host summary).
pub(all) struct WaitFacts {
  total : Int32
  running : Int32
  done : Int32
  cancelled : Int32
  failed : Int32
  error : Int32
}

///|
/// The journal hash-chain state. `verified` means every non-empty line carried the
/// journal fields, its `hash` matched the SHA-256 of its raw body, `prev` chained from the
/// genesis hash and `seq` was 1, 2, 3, ...; `broken` reports the first line that failed
/// (a torn tail therefore breaks verification while earlier events are still read);
/// `absent` means there is no journal; `unreadable` means the file exists but could not be
/// read. Never repaired, never rewritten.
pub(all) struct ChainFacts {
  state : String
  reason : String
  /// Number of valid event records read from the journal.
  records : Int32
}

///|
/// Facts derived from the journal, mirroring the host's `limes journal --summary` counts
/// without its prose. `kinds` is sorted by kind; `unknown` is in event order;
/// `waiting_tasks` is the sorted, unique set of task ids waited on while running that have
/// no `task.finished` record.
pub(all) struct JournalSummaryFacts {
  first_seq : UInt64
  last_seq : UInt64
  resume_count : Int32
  kinds : Array[(String, Int32)]
  unknown : Array[UnknownStartFacts]
  human_message_count : Int32
  task_requested : Int32
  task_started : Int32
  task_finished : Int32
  waits : WaitFacts
  waiting_tasks : Array[UInt64]
  chain : ChainFacts
}

///|
/// The host checkpoint as a factual state, never repaired or adopted.
///
/// - `state` is `"missing"` (no checkpoint file), `"verified"` (the transcript digest
///   matches and `journalSeq` is not past the journal), `"stale"` (the digest no longer
///   matches the transcript, or `journalSeq` points past the durable journal) or
///   `"invalid"` (unreadable, not JSON, not an object, or no `transcriptSha256`).
/// - `reason` is the factual reason, using the host's `verify_checkpoint` wording for
///   stale cases.
/// - `journal_seq` is the checkpoint's recorded `journalSeq` (`None` when absent or not an
///   unsigned integer); `latest_journal_seq` is the last valid journal event's `seq`
///   (0 when there is no journal). `events_after_checkpoint` counts journal events whose
///   `seq` is greater than the checkpoint position (a lagging checkpoint is still
///   `verified` when its digest matches — the host accepts that; the gap is reported as
///   this count, not hidden).
/// - `resume_count` is the checkpoint's `resumeCount`; `pending_calls` / `waiting_tasks`
///   are the lengths of the checkpoint's `pendingCalls` / `waitingTasks` arrays (`None`
///   for an older checkpoint that predates those facts); `inbox_offset`,
///   `transcript_sha256`, `transcript_bytes` and `written_at` are the recorded values
///   when present. The checkpoint's `task` copy is not projected: the journal events
///   (`session.started`, `session.resumed`) carry the task facts.
pub(all) struct CheckpointFacts {
  present : Bool
  state : String
  reason : String
  journal_seq : UInt64?
  latest_journal_seq : UInt64
  events_after_checkpoint : Int32
  resume_count : UInt64?
  pending_calls : Int32?
  waiting_tasks : Int32?
  inbox_offset : UInt64?
  transcript_sha256 : String?
  transcript_bytes : UInt64?
  written_at : UInt64?
}

///|
/// The complete read-only durable facts view for one session.
pub(all) struct SessionJournalFacts {
  session : String
  /// Whether `<home>/sessions/<id>` is a directory on this console.
  session_dir_present : Bool
  /// Whether `journal.jsonl` exists and could be read (even if it holds no valid event).
  available : Bool
  /// The newest `max_events` valid events, oldest first; raw event objects as read.
  events : Array[@json.Json]
  /// Every valid event in the journal (not just the returned page).
  event_count : Int32
  /// Whether `events` was bounded below `event_count`.
  events_truncated : Bool
  summary : JournalSummaryFacts
  checkpoint : CheckpointFacts
  /// Factual anomalies: missing journal/session directory, malformed journal lines,
  /// unsupported schema versions, a broken hash chain, or a checkpoint whose transcript
  /// digest was compared against an empty transcript. No advice is ever added here.
  warnings : Array[String]
}

///|
/// Read the durable facts for session `id` under `home`.
///
/// Read-only: every file is opened for reading only and nothing is created, renamed or
/// rewritten. Missing files are facts (`available: false`, `checkpoint.state: "missing"`);
/// malformed journal lines are skipped with a warning; a checkpoint is verified or
/// reported stale/invalid with a factual reason, never repaired.
///
/// `max_events` bounds the returned `events` array to the newest N valid events (default
/// [`MAX_RETURNED_EVENTS`]; 0 returns none). `summary` and `checkpoint` always cover the
/// whole journal.
pub fn read_session_journal(
  home : String,
  id : String,
  max_events~ : Int32 = MAX_RETURNED_EVENTS,
) -> SessionJournalFacts {
  let limit = if max_events < 0 { 0 } else { max_events }
  let sessions_root = join_path(home, "sessions")
  let session_dir = join_path(sessions_root, id)
  if !is_ordinary_session_id(id) {
    let warnings = [
      "the session id is not one ordinary path component; no journal or checkpoint was read",
    ]
    return empty_facts(id, false, warnings, 0UL)
  }
  if !path_is_dir(session_dir) {
    let warnings = [
      "the session directory is not present on this console; no journal or checkpoint was read",
    ]
    return empty_facts(id, false, warnings, 0UL)
  }
  let warnings : Array[String] = []
  let mut journal_exists = false
  let mut available = false
  let mut events : Array[@json.Json] = []
  let mut chain : ChainFacts = {
    state: "verified",
    reason: "journal chain ok (0 records)",
    records: 0,
  }
  let journal_path = join_path(session_dir, JOURNAL_FILE)
  let (exists, bytes_opt) = read_file_optional(journal_path)
  journal_exists = exists
  if !journal_exists {
    warnings.push("no journal.jsonl exists in the session directory")
    chain = {
      state: "absent",
      reason: "no journal exists for this session",
      records: 0,
    }
  } else {
    match bytes_opt {
      None => {
        warnings.push("journal.jsonl exists but could not be read")
        chain = {
          state: "unreadable",
          reason: "journal.jsonl could not be read",
          records: 0,
        }
      }
      Some(bytes) => {
        available = true
        let analyzed = analyze_journal_lines(
          split_lines(@utf8.decode_lossy(bytes)),
        )
        events = analyzed.events
        for warning in analyzed.warnings {
          warnings.push(warning)
        }
        chain = analyzed.chain
        if chain.state == "broken" {
          warnings.push("journal hash chain does not verify: " + chain.reason)
        }
      }
    }
  }
  let summary = summarize(events, chain)
  let checkpoint = analyze_checkpoint(
    session_dir,
    summary.last_seq,
    events,
    warnings,
  )
  let event_count = events.length()
  let returned_count = if event_count < limit { event_count } else { limit }
  let returned : Array[@json.Json] = []
  for i in (event_count - returned_count)..<event_count {
    returned.push(events[i])
  }
  {
    session: id,
    session_dir_present: true,
    available,
    events: returned,
    event_count,
    events_truncated: returned_count < event_count,
    summary,
    checkpoint,
    warnings,
  }
}

///|
/// The empty facts view used when the session directory is absent or the id is not a
/// single ordinary path component: no journal and no checkpoint were read.
fn empty_facts(
  id : String,
  session_dir_present : Bool,
  warnings : Array[String],
  latest_journal_seq : UInt64,
) -> SessionJournalFacts {
  {
    session: id,
    session_dir_present,
    available: false,
    events: [],
    event_count: 0,
    events_truncated: false,
    summary: {
      first_seq: 0UL,
      last_seq: 0UL,
      resume_count: 0,
      kinds: [],
      unknown: [],
      human_message_count: 0,
      task_requested: 0,
      task_started: 0,
      task_finished: 0,
      waits: {
        total: 0,
        running: 0,
        done: 0,
        cancelled: 0,
        failed: 0,
        error: 0,
      },
      waiting_tasks: [],
      chain: {
        state: "absent",
        reason: "no journal exists for this session",
        records: 0,
      },
    },
    checkpoint: checkpoint_base(latest_journal_seq),
    warnings,
  }
}

///|
/// Whether `id` is one ordinary path component: non-empty, no path separator, no `..`,
/// not hidden (leading dot) and no control characters. This is the same shape the
/// console's `validate_session_id` enforces; the server validates first, and this local
/// guard keeps a direct library call from reading outside `<home>/sessions`.
fn is_ordinary_session_id(id : String) -> Bool {
  if id.length() == 0 {
    return false
  }
  if id.contains("/") || id.contains("\\") {
    return false
  }
  if id.contains("..") {
    return false
  }
  if id.has_prefix(".") {
    return false
  }
  for ch in id {
    if ch.is_control() || ch == '\u{0}' {
      return false
    }
  }
  true
}

///|
/// Join a relative name onto a base path without normalising (the names joined here are
/// fixed file names and an already validated session id).
fn join_path(base : String, name : String) -> String {
  if name == "" {
    return base
  }
  if base == "" {
    return name
  }
  if base.has_suffix("/") {
    base + name
  } else {
    base + "/" + name
  }
}

///|
fn path_is_dir(path : String) -> Bool {
  @fs.is_dir(path) catch {
    _ => false
  }
}

///|
/// Read a file if it exists: `(exists, bytes)`. `exists` is false when the path is not
/// there; `Some` carries the bytes, `None` means the file exists but could not be read.
fn read_file_optional(path : String) -> (Bool, Bytes?) {
  if !@fs.path_exists(path) {
    return (false, None)
  }
  let bytes = @fs.read_file(path) catch { _ => return (true, None) }
  (true, Some(bytes))
}

///|
/// Strict UTF-8 decode: `Some` text, or `None` when the bytes are not valid UTF-8.
fn decode_utf8_strict(bytes : Bytes) -> String? {
  let text = @utf8.decode(bytes) catch { _ => return None }
  Some(text)
}

///|
/// Split text the way Rust's `BufRead::lines` does: on `\n`, dropping the empty element
/// after a final newline and stripping one trailing `\r` per line. Blank lines are kept
/// (their line numbers are the host's verification line numbers).
fn split_lines(text : String) -> Array[String] {
  let raw = text.split("\n").collect()
  let count = raw.length()
  let limit = if count > 0 && raw[count - 1].is_empty() && text.has_suffix("\n") {
    count - 1
  } else {
    count
  }
  let out : Array[String] = []
  for i in 0..<limit {
    let mut line = raw[i].to_owned()
    if line.has_suffix("\r") {
      line = line[:line.length() - 1].to_owned()
    }
    out.push(line)
  }
  out
}

///|
/// Parse a decimal `UInt64`: digits only, or a single leading `+` (the host's `as_u64`
/// accepts only unsigned integer JSON numbers, so this is used on the preserved JSON
/// number spelling).
fn parse_u64_decimal(raw : String) -> UInt64? {
  if raw.length() == 0 {
    return None
  }
  let bytes = @utf8.encode(raw)
  let mut i = 0
  if bytes[0].to_int() == 43 {
    i = 1
    if bytes.length() == 1 {
      return None
    }
  }
  let mut value : UInt64 = 0
  let limit : UInt64 = 18446744073709551615UL
  while i < bytes.length() {
    let b = bytes[i].to_int()
    if b < 48 || b > 57 {
      return None
    }
    let digit = (b - 48).to_uint64()
    if value > (limit - digit) / 10UL {
      return None
    }
    value = value * 10UL + digit
    i += 1
  }
  Some(value)
}

///|
/// An unsigned JSON integer, or `None` for a negative/fractional/non-number value. With
/// `preserve_number_repr=true` the original spelling is authoritative, so large values
/// do not lose precision through `Double`.
fn json_u64(value : @json.Json) -> UInt64? {
  match value {
    @json.Json::Number(number, repr~) =>
      match repr {
        Some(text) => parse_u64_decimal(text)
        None => {
          if number < 0.0 || number > 9007199254740991.0 {
            return None
          }
          let whole = number.to_int64()
          if whole.to_double() != number || whole < 0L {
            return None
          }
          Some(whole.reinterpret_as_uint64())
        }
      }
    _ => None
  }
}

///|
fn json_string_field(fields : Map[String, @json.Json], key : String) -> String? {
  match fields.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn json_u64_field(fields : Map[String, @json.Json], key : String) -> UInt64? {
  match fields.get(key) {
    Some(value) => json_u64(value)
    None => None
  }
}

///|
/// The event object's fields, when the value is an object with the journal fields: `ts`
/// (number), `seq` (unsigned integer), a non-empty `kind` string and a `data` member
/// (any JSON value). A line that fails this is malformed and skipped with a warning.
fn event_fields(value : @json.Json) -> Map[String, @json.Json]? {
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return None
  }
  if !fields.contains("data") {
    return None
  }
  match fields.get("ts") {
    Some(@json.Json::Number(_, ..)) => ()
    _ => return None
  }
  match fields.get("seq") {
    Some(seq) => if json_u64(seq) is None { return None }
    None => return None
  }
  match fields.get("kind") {
    Some(@json.Json::String(kind)) => if kind.is_empty() { return None }
    _ => return None
  }
  Some(fields)
}

///|
fn event_fields_of(event : @json.Json) -> Map[String, @json.Json] {
  match event {
    @json.Json::Object(fields) => fields
    _ => Map([])
  }
}

///|
fn event_kind(event : @json.Json) -> String {
  match event_fields_of(event).get("kind") {
    Some(@json.Json::String(kind)) => kind
    _ => ""
  }
}

///|
fn event_seq(event : @json.Json) -> UInt64? {
  json_u64_field(event_fields_of(event), "seq")
}

///|
/// The event's `data` object, or an empty map when `data` is not an object (the host's
/// `event.get("data").and_then(|data| data.get(key))` behaves the same way).
fn event_data(event : @json.Json) -> Map[String, @json.Json] {
  match event_fields_of(event).get("data") {
    Some(@json.Json::Object(data)) => data
    _ => Map([])
  }
}

///|
fn data_str_opt(event : @json.Json, key : String) -> String? {
  match event_data(event).get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn data_u64(event : @json.Json, key : String) -> UInt64? {
  match event_data(event).get(key) {
    Some(value) => json_u64(value)
    None => None
  }
}

///|
/// The first `limit` Unicode characters of `text` (the host caps checkpoint labels at 200
/// `chars`). MoonBit string slicing counts UTF-16 units, so iterate characters instead.
fn take_chars(text : String, limit : Int32) -> String {
  let out = StringBuilder()
  let mut count = 0
  for ch in text {
    if count >= limit {
      break
    }
    out.write_char(ch)
    count += 1
  }
  out.to_string()
}

///|
/// Parse a journal line as JSON, preserving number spellings so `ts`/`seq` round-trip.
fn parse_json_line(line : String) -> @json.Json? {
  let parsed = @json.parse(line, preserve_number_repr=true) catch {
    _ => return None
  }
  Some(parsed)
}

///|
/// Result of reading the journal lines: valid events, anomaly warnings and the chain state.
priv struct JournalAnalysis {
  events : Array[@json.Json]
  warnings : Array[String]
  chain : ChainFacts
}

///|
/// Verify one valid event line against the chain state, mirroring the host's `verify`:
/// the hash covers the raw body before `,"hash":"`, `prev` must equal the previous line's
/// hash (the genesis hash for the first), and `seq` must be 1, 2, 3, ... . Returns the
/// line hash on success or a factual reason on the first mismatch.
fn verify_event_line(
  line : String,
  fields : Map[String, @json.Json],
  previous : String,
  expected_seq : UInt64,
  lineno : Int32,
) -> Result[String, String] {
  let line_no = lineno.to_string()
  let marker = match line.rev_find(",\"hash\":\"") {
    Some(index) => index
    None => return Err("line " + line_no + " has no hash field")
  }
  let body = line[:marker].to_owned() + "}"
  let tail = line[marker + 9:]
  let hash_end = match tail.find("\"") {
    Some(index) => index
    None => return Err("line " + line_no + " has a malformed hash field")
  }
  let hash = tail[:hash_end].to_owned()
  if hash != sha256_hex_text(body) {
    return Err("line " + line_no + ": hash mismatch")
  }
  let prev_ok = match json_string_field(fields, "prev") {
    Some(prev) => prev == previous
    None => false
  }
  if !prev_ok {
    return Err("line " + line_no + ": prev does not match the previous hash")
  }
  let seq_ok = match json_u64_field(fields, "seq") {
    Some(seq) => seq == expected_seq
    None => false
  }
  if !seq_ok {
    return Err("line " + line_no + ": unexpected sequence number")
  }
  Ok(hash)
}

///|
/// Read the journal lines into events + warnings + chain state in one pass. Malformed
/// lines are skipped (reads tolerate a torn tail); the first malformed line or chain
/// mismatch breaks verification, while later valid events are still reported.
fn analyze_journal_lines(lines : Array[String]) -> JournalAnalysis {
  let events : Array[@json.Json] = []
  let warnings : Array[String] = []
  let mut chain_state = "verified"
  let mut chain_reason = ""
  let mut previous = GENESIS_HASH
  let mut expected_seq = 1UL
  for index in 0..<lines.length() {
    let line = lines[index]
    let lineno = index + 1
    if line.trim(chars=WHITESPACE).is_empty() {
      continue
    }
    let parsed = match parse_json_line(line) {
      Some(value) => value
      None => {
        warnings.push(
          "journal line " +
          lineno.to_string() +
          " is not valid JSON; the line was skipped",
        )
        if chain_state == "verified" {
          chain_state = "broken"
          chain_reason = "line " + lineno.to_string() + " is not valid JSON"
        }
        continue
      }
    }
    let fields = match event_fields(parsed) {
      Some(fields) => fields
      None => {
        warnings.push(
          "journal line " +
          lineno.to_string() +
          " does not have the journal event fields (ts, seq, kind, data); the line was skipped",
        )
        if chain_state == "verified" {
          chain_state = "broken"
          chain_reason = "line " +
            lineno.to_string() +
            " is not a journal event"
        }
        continue
      }
    }
    match fields.get("v") {
      Some(version_json) =>
        match json_u64(version_json) {
          Some(version) =>
            if version != JOURNAL_SCHEMA_VERSION {
              warnings.push(
                "journal line " +
                lineno.to_string() +
                " has an unsupported schema version (" +
                version.to_string() +
                "); the fields were read as written",
              )
            }
          None =>
            warnings.push(
              "journal line " +
              lineno.to_string() +
              " has an unsupported schema version value; the fields were read as written",
            )
        }
      None => ()
    }
    if chain_state == "verified" {
      match verify_event_line(line, fields, previous, expected_seq, lineno) {
        Ok(hash) => {
          previous = hash
          expected_seq += 1UL
        }
        Err(reason) => {
          chain_state = "broken"
          chain_reason = reason
        }
      }
    }
    events.push(parsed)
  }
  let records = events.length()
  if chain_state == "verified" {
    chain_reason = "journal chain ok (" + records.to_string() + " records)"
  }
  {
    events,
    warnings,
    chain: { state: chain_state, reason: chain_reason, records, },
  }
}

///|
/// Every `*.started` event whose call id has no matching `*.finished` record, in event
/// order; a `task.*` start is also resolved by `task.finished` for its `task_id`.
fn unresolved_started(events : Array[@json.Json]) -> Array[UnknownStartFacts] {
  let finished_calls : Map[String, Bool] = Map([])
  let finished_tasks : Map[UInt64, Bool] = Map([])
  for event in events {
    let kind = event_kind(event)
    if kind.has_suffix(".finished") {
      match data_str_opt(event, "call_id") {
        Some(call) => finished_calls[call] = true
        None => ()
      }
    }
    if kind == "task.finished" {
      match data_u64(event, "task_id") {
        Some(task) => finished_tasks[task] = true
        None => ()
      }
    }
  }
  let unknown : Array[UnknownStartFacts] = []
  for event in events {
    let kind = event_kind(event)
    if !kind.has_suffix(".started") {
      continue
    }
    let call_id = match data_str_opt(event, "call_id") {
      Some(call) => call
      None => continue
    }
    let task_id = data_u64(event, "task_id")
    let mut resolved = finished_calls.contains(call_id)
    if !resolved && kind.has_prefix("task.") {
      match task_id {
        Some(task) => if finished_tasks.contains(task) { resolved = true }
        None => ()
      }
    }
    if resolved {
      continue
    }
    let label = match data_str_opt(event, "label") {
      Some(text) => Some(take_chars(text, 200))
      None => None
    }
    unknown.push({ kind, call_id, task_id, label, })
  }
  unknown
}

///|
/// Lexicographic UTF-8 byte order (`str::cmp` in Rust / `BTreeMap<&str, _>` order).
/// MoonBit's `String` `Compare` is shortlex (length first), which would order `kinds`
/// differently from the host's sorted summary, so compare bytes explicitly.
fn lex_less(left : String, right : String) -> Bool {
  let a = @utf8.encode(left)
  let b = @utf8.encode(right)
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  let mut i = 0
  while i < n {
    let x = a[i].to_int()
    let y = b[i].to_int()
    if x != y {
      return x < y
    }
    i += 1
  }
  a.length() < b.length()
}

///|
/// Ascending lexicographic insertion sort for the `kinds` keys.
fn sort_strings_in_place(items : Array[String]) -> Unit {
  let n = items.length()
  let mut i = 1
  while i < n {
    let current = items[i]
    let mut j = i - 1
    while j >= 0 && lex_less(current, items[j]) {
      items[j + 1] = items[j]
      j -= 1
    }
    items[j + 1] = current
    i += 1
  }
}

///|
/// Ascending insertion sort for task ids.
fn sort_u64s_in_place(items : Array[UInt64]) -> Unit {
  let n = items.length()
  let mut i = 1
  while i < n {
    let current = items[i]
    let mut j = i - 1
    while j >= 0 && items[j] > current {
      items[j + 1] = items[j]
      j -= 1
    }
    items[j + 1] = current
    i += 1
  }
}

///|
/// Task ids waited on while `running` that have no `task.finished` record, sorted and
/// unique (the host's `waitingTasks`).
fn waiting_tasks_of(events : Array[@json.Json]) -> Array[UInt64] {
  let finished_tasks : Map[UInt64, Bool] = Map([])
  for event in events {
    if event_kind(event) == "task.finished" {
      match data_u64(event, "task_id") {
        Some(task) => finished_tasks[task] = true
        None => ()
      }
    }
  }
  let waiting : Map[UInt64, Bool] = Map([])
  for event in events {
    if event_kind(event) == "task.wait" {
      let is_running = match data_str_opt(event, "state") {
        Some(state) => state == "running"
        None => false
      }
      if is_running {
        match data_u64(event, "task_id") {
          Some(task) =>
            if !finished_tasks.contains(task) {
              waiting[task] = true
            }
          None => ()
        }
      }
    }
  }
  let ids : Array[UInt64] = []
  for task, _ in waiting {
    ids.push(task)
  }
  sort_u64s_in_place(ids)
  ids
}

///|
/// The summary counts over all valid events (host `limes journal --summary` facts).
fn summarize(
  events : Array[@json.Json],
  chain : ChainFacts,
) -> JournalSummaryFacts {
  let mut first_seq = 0UL
  let mut last_seq = 0UL
  if events.length() > 0 {
    first_seq = event_seq(events[0]).unwrap_or(0UL)
    last_seq = event_seq(events[events.length() - 1]).unwrap_or(0UL)
  }
  let kind_counts : Map[String, Int32] = Map([])
  let mut resume_count = 0
  let mut human_message_count = 0
  let mut task_requested = 0
  let mut task_started = 0
  let mut task_finished = 0
  let mut wait_total = 0
  let mut wait_running = 0
  let mut wait_done = 0
  let mut wait_cancelled = 0
  let mut wait_failed = 0
  let mut wait_error = 0
  for event in events {
    let kind = event_kind(event)
    kind_counts[kind] = kind_counts.get_or_default(kind, 0) + 1
    if kind == "session.resumed" {
      resume_count += 1
    }
    if kind == "human.message" {
      human_message_count += 1
    }
    if kind == "task.requested" {
      task_requested += 1
    }
    if kind == "task.started" {
      task_started += 1
    }
    if kind == "task.finished" {
      task_finished += 1
    }
    if kind == "task.wait" {
      wait_total += 1
      let state = match data_str_opt(event, "state") {
        Some(value) => value
        None => ""
      }
      if state == "running" {
        wait_running += 1
      } else if state == "done" {
        wait_done += 1
      } else if state == "cancelled" {
        wait_cancelled += 1
      } else if state == "failed" {
        wait_failed += 1
      } else if state == "error" {
        wait_error += 1
      }
    }
  }
  let kind_names : Array[String] = []
  for kind, _ in kind_counts {
    kind_names.push(kind)
  }
  sort_strings_in_place(kind_names)
  let kinds : Array[(String, Int32)] = []
  for kind in kind_names {
    kinds.push((kind, kind_counts.get_or_default(kind, 0)))
  }
  {
    first_seq,
    last_seq,
    resume_count,
    kinds,
    unknown: unresolved_started(events),
    human_message_count,
    task_requested,
    task_started,
    task_finished,
    waits: {
      total: wait_total,
      running: wait_running,
      done: wait_done,
      cancelled: wait_cancelled,
      failed: wait_failed,
      error: wait_error,
    },
    waiting_tasks: waiting_tasks_of(events),
    chain,
  }
}

///|
/// The missing-checkpoint view: no file at `checkpoints/latest.json`.
fn checkpoint_base(latest_journal_seq : UInt64) -> CheckpointFacts {
  {
    present: false,
    state: "missing",
    reason: "no checkpoint exists",
    journal_seq: None,
    latest_journal_seq,
    events_after_checkpoint: 0,
    resume_count: None,
    pending_calls: None,
    waiting_tasks: None,
    inbox_offset: None,
    transcript_sha256: None,
    transcript_bytes: None,
    written_at: None,
  }
}

///|
/// Mutable working state while a parsed checkpoint is classified, so a later invalid
/// field does not discard the fields that did parse.
priv struct CheckpointDraft {
  mut present : Bool
  mut state : String
  mut reason : String
  mut journal_seq : UInt64?
  latest_journal_seq : UInt64
  mut events_after_checkpoint : Int32
  mut resume_count : UInt64?
  mut pending_calls : Int32?
  mut waiting_tasks : Int32?
  mut inbox_offset : UInt64?
  mut transcript_sha256 : String?
  mut transcript_bytes : UInt64?
  mut written_at : UInt64?
}

///|
fn CheckpointDraft::new(latest_journal_seq : UInt64) -> CheckpointDraft {
  {
    present: false,
    state: "missing",
    reason: "no checkpoint exists",
    journal_seq: None,
    latest_journal_seq,
    events_after_checkpoint: 0,
    resume_count: None,
    pending_calls: None,
    waiting_tasks: None,
    inbox_offset: None,
    transcript_sha256: None,
    transcript_bytes: None,
    written_at: None,
  }
}

///|
fn CheckpointDraft::finish(self : CheckpointDraft) -> CheckpointFacts {
  {
    present: self.present,
    state: self.state,
    reason: self.reason,
    journal_seq: self.journal_seq,
    latest_journal_seq: self.latest_journal_seq,
    events_after_checkpoint: self.events_after_checkpoint,
    resume_count: self.resume_count,
    pending_calls: self.pending_calls,
    waiting_tasks: self.waiting_tasks,
    inbox_offset: self.inbox_offset,
    transcript_sha256: self.transcript_sha256,
    transcript_bytes: self.transcript_bytes,
    written_at: self.written_at,
  }
}

///|
fn array_len_field(fields : Map[String, @json.Json], key : String) -> Int32? {
  match fields.get(key) {
    Some(@json.Json::Array(items)) => Some(items.length())
    _ => None
  }
}

///|
/// Classify the checkpoint against the transcript the host hashed and the journal's last
/// sequence number. Mirrors `crates/host/src/journal.rs::verify_checkpoint` exactly:
/// digest mismatch first ("stale"), then `journalSeq` past the journal ("stale"),
/// otherwise "verified"; a missing transcript is hashed as empty (with a warning). Never
/// repairs or rewrites the checkpoint.
fn analyze_checkpoint(
  session_dir : String,
  latest_journal_seq : UInt64,
  events : Array[@json.Json],
  warnings : Array[String],
) -> CheckpointFacts {
  let path = join_path(join_path(session_dir, "checkpoints"), "latest.json")
  let (exists, bytes_opt) = read_file_optional(path)
  if !exists {
    return checkpoint_base(latest_journal_seq)
  }
  let draft = CheckpointDraft::new(latest_journal_seq)
  draft.present = true
  let bytes = match bytes_opt {
    Some(bytes) => bytes
    None => {
      draft.state = "invalid"
      draft.reason = "checkpoint file could not be read"
      return draft.finish()
    }
  }
  let text = @utf8.decode(bytes) catch {
    _ => {
      draft.state = "invalid"
      draft.reason = "checkpoint file is not valid UTF-8"
      return draft.finish()
    }
  }
  let parsed = @json.parse(text, preserve_number_repr=true) catch {
    error => {
      draft.state = "invalid"
      draft.reason = "checkpoint file is not valid JSON: " + error.to_string()
      return draft.finish()
    }
  }
  let fields = match parsed {
    @json.Json::Object(fields) => fields
    _ => {
      draft.state = "invalid"
      draft.reason = "checkpoint is not a JSON object"
      return draft.finish()
    }
  }
  draft.journal_seq = json_u64_field(fields, "journalSeq")
  draft.resume_count = json_u64_field(fields, "resumeCount")
  draft.pending_calls = array_len_field(fields, "pendingCalls")
  draft.waiting_tasks = array_len_field(fields, "waitingTasks")
  draft.inbox_offset = json_u64_field(fields, "inboxOffset")
  draft.transcript_bytes = json_u64_field(fields, "transcriptBytes")
  draft.written_at = json_u64_field(fields, "writtenAt")
  let expected_sha = match json_string_field(fields, "transcriptSha256") {
    Some(value) => value
    None => {
      draft.state = "invalid"
      draft.reason = "checkpoint has no transcriptSha256"
      return draft.finish()
    }
  }
  draft.transcript_sha256 = Some(expected_sha)
  // The host reads the transcript as UTF-8 text, defaulting to "" on any failure.
  let transcript_path = join_path(
    join_path(session_dir, "memory"),
    "transcript.json",
  )
  let (transcript_exists, transcript_bytes_opt) = read_file_optional(
    transcript_path,
  )
  let mut transcript_text = ""
  if !transcript_exists {
    warnings.push(
      "session memory/transcript.json is not present; the checkpoint transcript digest was compared against an empty transcript",
    )
  } else {
    match transcript_bytes_opt {
      None =>
        warnings.push(
          "session memory/transcript.json could not be read; the checkpoint transcript digest was compared against an empty transcript",
        )
      Some(raw) =>
        match decode_utf8_strict(raw) {
          Some(value) => transcript_text = value
          None =>
            warnings.push(
              "session memory/transcript.json is not valid UTF-8; the checkpoint transcript digest was compared against an empty transcript",
            )
        }
    }
  }
  let actual_sha = sha256_hex_text(transcript_text)
  if actual_sha != expected_sha {
    draft.state = "stale"
    draft.reason = "checkpoint transcript digest is stale"
    return draft.finish()
  }
  let mut checkpoint_seq = 0UL
  match draft.journal_seq {
    Some(seq) => checkpoint_seq = seq
    None =>
      warnings.push("checkpoint has no usable journalSeq; it was compared as 0")
  }
  if checkpoint_seq > latest_journal_seq {
    draft.state = "stale"
    draft.reason = "checkpoint points past the durable journal"
    return draft.finish()
  }
  let mut after = 0
  for event in events {
    match event_seq(event) {
      Some(seq) => if seq > checkpoint_seq { after += 1 }
      None => ()
    }
  }
  draft.events_after_checkpoint = after
  draft.state = "verified"
  draft.reason = if after == 0 {
    "checkpoint verified against the transcript and journal"
  } else {
    "checkpoint verified against the transcript and journal; " +
    after.to_string() +
    " journal event(s) have a sequence number above the checkpoint journalSeq"
  }
  draft.finish()
}

// ---------------------------------------------------------------------------------------
// JSON projection (the `GET /api/sessions/{id}/journal` body).
//
// The wire shape is one object owned here so the durable model and the HTTP response
// cannot drift; the server handler only adds the id/session resolution and status codes.
// ---------------------------------------------------------------------------------------

///|
fn j_u64(value : UInt64) -> @json.Json {
  @json.Json::number(value.to_double(), repr=value.to_string())
}

///|
fn j_int(value : Int32) -> @json.Json {
  @json.Json::number(value.to_double(), repr=value.to_string())
}

///|
fn j_opt_u64(value : UInt64?) -> @json.Json {
  match value {
    Some(value) => j_u64(value)
    None => @json.Json::null()
  }
}

///|
fn j_opt_int(value : Int32?) -> @json.Json {
  match value {
    Some(value) => j_int(value)
    None => @json.Json::null()
  }
}

///|
fn j_opt_str(value : String?) -> @json.Json {
  match value {
    Some(value) => @json.Json::string(value)
    None => @json.Json::null()
  }
}

///|
fn j_unknown(value : UnknownStartFacts) -> @json.Json {
  let fields : Map[String, @json.Json] = {
    "kind": @json.Json::string(value.kind),
    "call_id": @json.Json::string(value.call_id),
  }
  match value.task_id {
    Some(task_id) => fields["task_id"] = j_u64(task_id)
    None => ()
  }
  match value.label {
    Some(label) => fields["label"] = @json.Json::string(label)
    None => ()
  }
  @json.Json::object(fields)
}

///|
fn j_chain(value : ChainFacts) -> @json.Json {
  @json.Json::object({
    "state": @json.Json::string(value.state),
    "reason": @json.Json::string(value.reason),
    "records": j_int(value.records),
  })
}

///|
fn j_summary(
  value : JournalSummaryFacts,
  event_count : Int32,
  returned_event_count : Int32,
  events_truncated : Bool,
) -> @json.Json {
  let kinds : Map[String, @json.Json] = Map([])
  for entry in value.kinds {
    kinds[entry.0] = j_int(entry.1)
  }
  let unknown : Array[@json.Json] = []
  for start in value.unknown {
    unknown.push(j_unknown(start))
  }
  let waiting : Array[@json.Json] = []
  for task in value.waiting_tasks {
    waiting.push(j_u64(task))
  }
  @json.Json::object({
    "event_count": j_int(event_count),
    "returned_event_count": j_int(returned_event_count),
    "events_truncated": @json.Json::boolean(events_truncated),
    "first_seq": j_u64(value.first_seq),
    "last_seq": j_u64(value.last_seq),
    "resume_count": j_int(value.resume_count),
    "kinds": @json.Json::object(kinds),
    "unknown": @json.Json::array(unknown),
    "human_message_count": j_int(value.human_message_count),
    "task_counts": @json.Json::object({
      "requested": j_int(value.task_requested),
      "started": j_int(value.task_started),
      "finished": j_int(value.task_finished),
    }),
    "waits": @json.Json::object({
      "total": j_int(value.waits.total),
      "running": j_int(value.waits.running),
      "done": j_int(value.waits.done),
      "cancelled": j_int(value.waits.cancelled),
      "failed": j_int(value.waits.failed),
      "error": j_int(value.waits.error),
    }),
    "waiting_tasks": @json.Json::array(waiting),
    "chain": j_chain(value.chain),
  })
}

///|
fn j_checkpoint(value : CheckpointFacts) -> @json.Json {
  @json.Json::object({
    "present": @json.Json::boolean(value.present),
    "state": @json.Json::string(value.state),
    "reason": @json.Json::string(value.reason),
    "journal_seq": j_opt_u64(value.journal_seq),
    "latest_journal_seq": j_u64(value.latest_journal_seq),
    "events_after_checkpoint": j_int(value.events_after_checkpoint),
    "resume_count": j_opt_u64(value.resume_count),
    "pending_calls": j_opt_int(value.pending_calls),
    "waiting_tasks": j_opt_int(value.waiting_tasks),
    "inbox_offset": j_opt_u64(value.inbox_offset),
    "transcript_sha256": j_opt_str(value.transcript_sha256),
    "transcript_bytes": j_opt_u64(value.transcript_bytes),
    "written_at": j_opt_u64(value.written_at),
  })
}

///|
/// The `GET /api/sessions/{id}/journal` JSON body:
///
/// ```text
/// {
///   "session": "<id>",
///   "available": <bool>,
///   "events": [ <raw journal event objects, newest N oldest-first> ],
///   "summary": {
///     "event_count": <all valid events>, "returned_event_count": <len(events)>,
///     "events_truncated": <bool>, "first_seq": <u64>, "last_seq": <u64>,
///     "resume_count": <n>, "kinds": { "<kind>": <n>, ... },
///     "unknown": [ { "kind", "call_id", "task_id"?, "label"? }, ... ],
///     "human_message_count": <n>,
///     "task_counts": { "requested", "started", "finished" },
///     "waits": { "total", "running", "done", "cancelled", "failed", "error" },
///     "waiting_tasks": [ <task_id>, ... ],
///     "chain": { "state", "reason", "records" }
///   },
///   "checkpoint": {
///     "present", "state", "reason", "journal_seq", "latest_journal_seq",
///     "events_after_checkpoint", "resume_count", "pending_calls", "waiting_tasks",
///     "inbox_offset", "transcript_sha256", "transcript_bytes", "written_at"
///   },
///   "warnings": [ "<fact>", ... ]
/// }
/// ```
///
/// Nothing here is a recommendation: started-without-finished operations are `unknown`,
/// a stale or invalid checkpoint states its reason, and no retry/replay/resume is
/// suggested or performed.
pub fn SessionJournalFacts::to_json(self : SessionJournalFacts) -> @json.Json {
  let events : Array[@json.Json] = []
  for event in self.events {
    events.push(event)
  }
  let warnings : Array[@json.Json] = []
  for warning in self.warnings {
    warnings.push(@json.Json::string(warning))
  }
  @json.Json::object({
    "session": @json.Json::string(self.session),
    "available": @json.Json::boolean(self.available),
    "events": @json.Json::array(events),
    "summary": j_summary(
      self.summary,
      self.event_count,
      self.events.length(),
      self.events_truncated,
    ),
    "checkpoint": j_checkpoint(self.checkpoint),
    "warnings": @json.Json::array(warnings),
  })
}
