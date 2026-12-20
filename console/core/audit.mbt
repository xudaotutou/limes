// The console's own audit trail: one JSON line per control action (P2-4).
//
// This file is **not** the gateway's usage ledger and does not replace it:
//
// | file | written by | answers |
// |---|---|---|
// | $LIMES_HOME/console-audit.jsonl | the console | who asked the control plane to do what (launch, stop, message), when, against which session, and whether it worked |
// | the gateway's usage.jsonl (audit docs) | the gateway | what a model call cost, hash-chained |
//
// They are complementary by construction: the console never sees a provider response and the
// gateway never sees an HTTP request, so neither can answer the other's question. "Who spent
// this dollar" needs both: the ledger's optional owner field (written by the gateway from
// LIMES_LEDGER_OWNER, which the launcher sets per session) joins the spend to the user, and
// this file joins the user to the actions they requested.
//
// One line per action, append-only, under the same rule as launches.jsonl: it is the
// console's evidence, written outside every directory a launched agent can write (the agent
// sees $LIMES_HOME read-only). A failed append is reported on stderr and does **not** fail
// the request: the action already happened, and refusing to answer after doing the work would
// be worse than a missing audit line. The warning is the operational signal that the disk is
// full or the volume is read-only.
//
// Values that come from a caller (user, session) are validated upstream
// (validate_user_name, validate_session_id) and are written as JSON strings, so a newline
// cannot forge an extra record.
//
// Concurrency: the MoonBit console runs on a single-threaded async event loop and the append
// is one synchronous open+write+close, so two actions cannot interleave inside one line; the
// Rust mutex is not needed. The file is opened with append semantics (O_APPEND on Unix), so
// a second process appending to the same file still gets atomic line appends.

///|
/// The console's own append-only audit file, under $LIMES_HOME.
pub const CONSOLE_AUDIT_FILE : String = "console-audit.jsonl"

///|
/// A session was started through POST /api/sessions.
pub const ACTION_LAUNCH : String = "launch"

///|
/// A stop was requested: either DELETE /api/sessions/{id} (containers/Pod) or
/// POST /api/sessions/{id}/stop (SIGUSR1 to the socket agent container or, on the legacy
/// local backend, to the host named by <session>/host.pid). Both are "stop" because both are
/// the same intent from a person; the endpoint that carried it is in the request log, not
/// needed in the audit row.
pub const ACTION_STOP : String = "stop"

///|
/// A human message was appended to a session's inbox.
pub const ACTION_MESSAGE : String = "message"

///|
/// Files were attached to a session (POST /api/sessions with `sources`): the seed was
/// materialized from the staged uploads. `ok` is false when the sources could not be
/// materialized or the launch they were attached to failed.
pub const ACTION_ATTACH : String = "attach"

///|
/// A workspace file was pinned as an artifact (POST /api/sessions/{id}/artifacts).
pub const ACTION_ARTIFACT_PIN : String = "artifact_pin"

///|
/// An artifact snapshot was downloaded (GET /api/sessions/{id}/artifacts/{aid}).
pub const ACTION_ARTIFACT_DOWNLOAD : String = "artifact_download"

///|
/// One line of $LIMES_HOME/console-audit.jsonl.
pub(all) struct ConsoleAuditEntry {
  /// Unix seconds when the action was recorded.
  ts : UInt64
  /// The authenticated user who asked for it.
  user : String
  /// launch, stop or message.
  action : String
  /// The session the action targeted.
  session : String
  /// Whether the action succeeded.
  ok : Bool
}

///|
/// One JSON line, with the documented field order: ts, user, action, session, ok.
pub fn ConsoleAuditEntry::to_json_line(self : ConsoleAuditEntry) -> String {
  "{\"ts\":" +
  self.ts.to_string() +
  ",\"user\":\"" +
  json_escape(self.user) +
  "\",\"action\":\"" +
  json_escape(self.action) +
  "\",\"session\":\"" +
  json_escape(self.session) +
  "\",\"ok\":" +
  (if self.ok { "true" } else { "false" }) +
  "}"
}

///|
/// Append one audit entry to <home>/console-audit.jsonl.
pub fn append(home : String, entry : ConsoleAuditEntry) -> Result[Unit, String] {
  match create_dir_all(home) {
    Err(error) => return Err("could not create " + home + ": " + error)
    Ok(_) => ()
  }
  let path = join_path(home, CONSOLE_AUDIT_FILE)
  let line = entry.to_json_line()
  let file = @fs.open(
    path,
    mode=@fs.WriteOnly,
    create_mode=@fs.OpenOrCreate,
    append=true,
    permission=0o644,
  ) catch {
    @fs.IOError(message) => return Err(message)
    error => return Err(error.to_string())
  }
  defer file.close()
  file.write(@utf8.encode(line + "\n")) catch {
    @fs.IOError(message) => return Err(message)
    error => return Err(error.to_string())
  }
  Ok(())
}

///|
/// Record an action, best effort: a failure is a loud warning, never a failed request.
pub fn record(
  home : String,
  user : String,
  action : String,
  session : String,
  ok : Bool,
) -> Unit {
  let entry : ConsoleAuditEntry = {
    ts: now_seconds(),
    user,
    action,
    session,
    ok,
  }
  match append(home, entry) {
    Ok(_) => ()
    Err(error) =>
      eprintln(
        "limes-console: warning: could not append to \{join_path(home, CONSOLE_AUDIT_FILE)}: \{error}",
      )
  }
}
