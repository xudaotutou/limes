// The console's own audit trail: one row per control action (P2-4).
//
// This table is **not** the gateway's usage ledger and does not replace it:
//
// | store | written by | answers |
// |---|---|---|
// | console_audit in $LIMES_HOME/console.db | the console | who asked the control plane to do what (launch, stop, message, attach, artifact_pin, artifact_download, human_file, git_push, project_create/update/delete, provider_create/update/delete, mcp_server_create/update/delete, skill_import/update/delete, secret_set/delete, toolhost_start/stop/restart), when, against which session/project or registry target (the schema-v6 `detail` JSON object), and whether it worked |
// | the gateway's usage.jsonl (audit docs) | the gateway | what a model call cost, hash-chained |
//
// They are complementary by construction: the console never sees a provider response and the
// gateway never sees an HTTP request, so neither can answer the other's question. "Who spent
// this dollar" needs both: the ledger's optional owner field (written by the gateway from
// LIMES_LEDGER_OWNER, which the launcher sets per session) joins the spend to the user, and
// this table joins the user to the actions they requested.
//
// One row per action, append-only (SQLite triggers refuse UPDATE/DELETE), under the same rule
// as the launch records: it is the console's evidence, written to the host-owned
// `<home>/console.db` outside every directory a launched agent can write (the agent sees
// $LIMES_HOME read-only, and the DB file is 0600). A failed append is reported on stderr and
// does **not** fail the request: the action already happened, and refusing to answer after
// doing the work would be worse than a missing audit row. The warning is the operational
// signal that the disk is full or the volume is read-only.
//
// Values that come from a caller (user, session) are validated upstream
// (validate_user_name, validate_session_id) and are stored as typed SQLite values (not JSON
// text), so a newline cannot forge an extra record.
//
// Core owns the action vocabulary, entry shape and best-effort policy; the append-only store
// is a port. The composition root installs a `ConsoleAuditSink` with `install_audit_sink`:
// the server installs the SQLite adapter (`console/db.append_audit`, one transaction per row,
// WAL + synchronous=FULL), and tests install an in-memory sink. Without an installed sink,
// `append` fails predictably and `record` warns without failing the request.

///|
/// Legacy name of the pre-SQLite audit file. `console/db` imports it once and renames it
/// to `<name>.imported`; the console no longer writes it.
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
/// A human file was attached to a running session's human channel
/// (POST /api/sessions/{id}/human-files). `ok` is false when the attach failed
/// (session not running, duplicate name, limit, bad upload or write failure).
pub const ACTION_HUMAN_FILE : String = "human_file"

///|
/// A session branch was pushed to its repository remote (POST /api/sessions/{id}/push).
/// `ok` is false for a push attempt that failed after the session was in scope.
pub const ACTION_GIT_PUSH : String = "git_push"

///|
/// A project record was created (POST /api/projects).
pub const ACTION_PROJECT_CREATE : String = "project_create"

///|
/// A project record was replaced (PUT /api/projects/{id}).
pub const ACTION_PROJECT_UPDATE : String = "project_update"

///|
/// A project record was deleted (DELETE /api/projects/{id}).
pub const ACTION_PROJECT_DELETE : String = "project_delete"

///|
/// An LLM provider record was created (POST /api/providers).
pub const ACTION_PROVIDER_CREATE : String = "provider_create"

///|
/// An LLM provider record was updated or rotated (PUT /api/providers/{name}).
pub const ACTION_PROVIDER_UPDATE : String = "provider_update"

///|
/// An LLM provider record was deleted (DELETE /api/providers/{name}).
pub const ACTION_PROVIDER_DELETE : String = "provider_delete"

///|
/// An MCP server record was created (POST /api/mcp-servers).
pub const ACTION_MCP_SERVER_CREATE : String = "mcp_server_create"

///|
/// An MCP server record was updated (PUT /api/mcp-servers/{name}).
pub const ACTION_MCP_SERVER_UPDATE : String = "mcp_server_update"

///|
/// An MCP server record was deleted (DELETE /api/mcp-servers/{name}).
pub const ACTION_MCP_SERVER_DELETE : String = "mcp_server_delete"

///|
/// Skills were imported from a Git repository (POST /api/skills/import).
pub const ACTION_SKILL_IMPORT : String = "skill_import"

///|
/// An imported skill was enabled or disabled (PUT /api/skills/{name}).
pub const ACTION_SKILL_UPDATE : String = "skill_update"

///|
/// An imported skill was deleted (DELETE /api/skills/{name}).
pub const ACTION_SKILL_DELETE : String = "skill_delete"

///|
/// A secret was written to the console secret store (POST /api/secrets or a credential
/// rotation). The audit row records the action, never the secret value.
pub const ACTION_SECRET_SET : String = "secret_set"

///|
/// A secret was deleted from the console secret store (DELETE /api/secrets/{id}).
pub const ACTION_SECRET_DELETE : String = "secret_delete"

///|
/// The managed local toolhost container was started by a person (POST /api/toolhost/start).
/// `ok` is false when the image is missing or the runtime refused. The console's own
/// startup starts the container without a person action and writes no audit row.
pub const ACTION_TOOLHOST_START : String = "toolhost_start"

///|
/// The managed local toolhost container was stopped (POST /api/toolhost/stop). The host
/// entry's `down` removes the container without writing to `console.db`; it is not audited.
pub const ACTION_TOOLHOST_STOP : String = "toolhost_stop"

///|
/// The managed local toolhost container was restarted (POST /api/toolhost/restart).
pub const ACTION_TOOLHOST_RESTART : String = "toolhost_restart"

///|
/// One audit entry: the pre-SQLite JSON line shape, kept for the pure serializer and tests.
pub(all) struct ConsoleAuditEntry {
  /// Unix seconds when the action was recorded.
  ts : UInt64
  /// The authenticated user who asked for it.
  user : String
  /// One of the ACTION_* constants (the eleven session/file actions plus the fourteen
  /// person registry actions: provider/mcp server/skill/secret/toolhost).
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
/// The audit store port installed at composition time. `core` never imports the SQLite
/// adapter: the server maps the adapter's `append_audit` and `control_db_path` onto this
/// shape, while tests install an in-memory sink.
pub(all) struct ConsoleAuditSink {
  /// Append one entry (with its optional schema-v6 detail) to the append-only audit store.
  /// `home` is the console state root; the sink owns the store location and row shape.
  append : (String, ConsoleAuditEntry, String) -> Result[Unit, String]
  /// Human-readable store location for the best-effort warning in `record`.
  store_path : (String) -> String
}

///|
/// The installed audit sink, or `None` before composition installs one.
let installed_audit_sink : Ref[ConsoleAuditSink?] = Ref(None)

///|
/// Install the audit sink used by `append` and `record`. Called by the server's composition
/// root (and by tests); installing again replaces the previous sink.
pub fn install_audit_sink(sink : ConsoleAuditSink) -> Unit {
  installed_audit_sink.val = Some(sink)
}

///|
/// Remove the installed audit sink. Production never calls this; tests use it to check the
/// predictable no-sink behavior.
pub fn clear_audit_sink() -> Unit {
  installed_audit_sink.val = None
}

///|
/// Append one audit entry through the installed audit sink (the server wires it to the
/// `console_audit` table in `<home>/console.db`).
///
/// `detail` is the optional schema-v6 target detail: a small JSON object string (for example
/// `{"name":"p1"}` or `{"id":"sec_...","kind":"credential","label":"p1 key"}`), never a secret
/// value. It defaults to `""` for the legacy/session actions and for old rows.
pub fn append(
  home : String,
  entry : ConsoleAuditEntry,
  detail~ : String = "",
) -> Result[Unit, String] {
  match installed_audit_sink.val {
    Some(sink) => (sink.append)(home, entry, detail)
    None =>
      Err(
        "console audit sink is not installed (install_audit_sink must run at composition time)",
      )
  }
}

///|
/// Record an action, best effort: a failure is a loud warning, never a failed request.
///
/// `detail` is the optional schema-v6 target detail JSON object string; callers that target
/// a person-managed registry object (provider, MCP server, skill, secret, toolhost) pass a
/// small stable object that identifies it and never contains a credential/secret value.
/// Session-scoped and legacy actions omit it and keep `""`.
pub fn record(
  home : String,
  user : String,
  action : String,
  session : String,
  ok : Bool,
  detail~ : String = "",
) -> Unit {
  let entry : ConsoleAuditEntry = {
    ts: now_seconds(),
    user,
    action,
    session,
    ok,
  }
  match append(home, entry, detail~) {
    Ok(_) => ()
    Err(error) =>
      match installed_audit_sink.val {
        Some(sink) =>
          eprintln(
            "limes-console: warning: could not append to \{(sink.store_path)(home)}: \{error}",
          )
        None =>
          eprintln(
            "limes-console: warning: could not append an audit record under \{home}: \{error}",
          )
      }
  }
}
