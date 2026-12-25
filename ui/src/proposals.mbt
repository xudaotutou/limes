///|
/// ADR 0033 Phase 1: the person view for **model-proposed tools** (tool sedimentation).
///
/// A model in a builder session can explicitly propose a tool artifact it built and tested
/// (`limes_control` / `tool.propose`); the console validates it. Empty-permission (pure-compute)
/// tools auto-activate; any capability request (`fs`/`net`/`env`/`process`) waits as `pending`
/// for the person's **capability grant**. This view is the person's side: it shows the facts
/// (status, scope, requesting session, requested capabilities, validation record, created /
/// activated / revoked times, and whether an active tool is being served by the console-managed
/// toolhost) and offers exactly three capability actions: **Grant capabilities**, **Reject**,
/// **Revoke**. It never recommends, ranks, auto-grants or judges whether an abstraction is worth
/// keeping — that judgment is the model's (Freehand); the person grants capabilities and
/// safety. Nothing here injects tools or prompts, and no tool is selected automatically.
///
/// The view is separate from the read-only Tool artifacts panel (`GET /api/tools`, the person
/// registry): that panel and its ids/tests are unchanged; this one reads `/api/tool-proposals`.

///|
/// One `tool` row from `GET /api/tool-proposals` (newest first). `permissions` is a display
/// summary — `"none (pure compute)"` for an effectively empty capability request, otherwise the
/// compact requested-permissions JSON — never an object coerced to `[object Object]` and never
/// a secret. `session_id` is `""` when the API sent `null` (no proposing session).
struct ToolProposal {
  id : String
  name : String
  version : String
  description : String
  status : String
  scope : String
  session_id : String
  permissions : String
  has_validation : Bool
  created_at : String
  activated_at : String
  revoked_at : String
  served : Bool
}

// ---------------------------------------------------------------------------------------
// Static copy (Freehand: facts and the capability question, never a quality verdict)
// ---------------------------------------------------------------------------------------

///|
/// The Freehand explanation shown at the top of the view: who proposes, what auto-activates,
/// what the person is deciding (capabilities and safety, not whether the abstraction is worth
/// keeping), and that nothing is selected automatically.
fn proposals_hint_text() -> String {
  "Model-proposed tools come from a model in a builder session (limes_control / tool.propose). Pure-compute tools with no capability requests auto-activate; any capability request (files, network, environment, process) waits here for your capability grant. You grant capabilities and safety, not whether the abstraction is worth keeping. No tool is selected or injected automatically."
}

///|
/// The empty-list fact: where a proposal comes from.
fn proposals_empty_text() -> String {
  "No tool proposals yet. A model in a builder session can propose one with limes_control/tool.propose."
}

///|
/// The served fact for an active tool: whether the console-managed toolhost (or the
/// `LIMES_TOOLHOST_URL` external override) is actually serving it, with the hint when it is not.
fn proposal_served_text(served : Bool) -> String {
  if served {
    "Served"
  } else {
    "Not served: start the toolhost from the Toolhost view"
  }
}

///|
/// The validation fact: the API sends the parsed build validation record or `null`.
fn proposal_validation_text(has_validation : Bool) -> String {
  if has_validation {
    "validation recorded"
  } else {
    "no validation record"
  }
}

///|
/// The status word on a card, as the API sent it (`pending`, `active`, `rejected`, `revoked`).
fn proposal_status_text(status : String) -> String {
  if status == "" {
    "unknown"
  } else {
    status
  }
}

///|
/// The card's scope fact for non-pending rows. Pending rows show the grant-scope `<select>`
/// instead; `#proposal-session-<i>` carries the proposing session id in both cases.
fn proposal_scope_label(scope : String, session_id : String) -> String {
  if scope == "shared" {
    "shared"
  } else if scope == "session" {
    if session_id != "" {
      "session " + session_id
    } else {
      "session"
    }
  } else if scope == "" {
    "unknown"
  } else {
    scope
  }
}

///|
/// The proposing-session fact: the session id when the proposal came from one, or a plain
/// "no proposing session" (those can only be granted/kept shared).
fn proposal_session_text(session_id : String) -> String {
  if session_id != "" {
    "proposing session: " + session_id
  } else {
    "no proposing session"
  }
}

///|
/// `name v<version>` (or just the name when the version is blank), used in notices/labels.
fn proposal_label(proposal : ToolProposal) -> String {
  if proposal.version != "" {
    proposal.name + " v" + proposal.version
  } else {
    proposal.name
  }
}

///|
/// `created … · activated … · revoked …` — only the timestamps the API actually sent, so a
/// rejected card does not invent a rejection time and a pending card has only `created`.
fn proposal_times_text(proposal : ToolProposal) -> String {
  let parts : Array[String] = []
  if proposal.created_at != "" {
    parts.push("created " + proposal.created_at)
  }
  if proposal.activated_at != "" {
    parts.push("activated " + proposal.activated_at)
  }
  if proposal.revoked_at != "" {
    parts.push("revoked " + proposal.revoked_at)
  }
  parts.join(" · ")
}

///|
/// The default grant scope: `session` when the proposal names a proposing session, otherwise
/// `shared` (there is no session to scope it to, and the API refuses a session grant then).
fn proposal_default_scope(session_id : String) -> String {
  if session_id != "" {
    "session"
  } else {
    "shared"
  }
}

///|
/// Only `session` and `shared` are valid grant scopes; anything else is treated as `session`
/// (the API's default). The select only offers valid values; this keeps the body well-formed.
fn normalize_grant_scope(scope : String) -> String {
  if scope == "shared" {
    "shared"
  } else {
    "session"
  }
}

///|
/// `POST /api/tool-proposals/{id}/grant` body: the chosen scope, always explicit.
fn grant_body(scope : String) -> String {
  let entries : Array[(String, Json)] = [
    ("scope", Json::string(normalize_grant_scope(scope))),
  ]
  Json::object(Map::Map(entries)).stringify()
}

///|
/// `POST /api/tool-proposals/{id}/reject` body: `{"reason": "…"}` when a non-blank reason was
/// typed, otherwise `{}`. The reason is trimmed; the console records it in the control event.
fn reject_body(reason : String) -> String {
  let trimmed = reason.trim().to_owned()
  if trimmed == "" {
    "{}"
  } else {
    let entries : Array[(String, Json)] = [("reason", Json::string(trimmed))]
    Json::object(Map::Map(entries)).stringify()
  }
}

///|
/// `POST /api/tool-proposals/{id}/revoke` body: `{}` (revoking takes no arguments).
fn revoke_body() -> String {
  "{}"
}

///|
/// The action's wording in error notices: the operation is named, never a quality verdict.
fn proposal_action_what(action : String) -> String {
  match action {
    "grant" => "grant capabilities"
    "reject" => "reject the proposal"
    "revoke" => "revoke the tool"
    other => other
  }
}

///|
/// A refused action's notice: `could not <what> (HTTP <status>): <console sentence>`. The
/// console's error JSON `error` string is shown verbatim; a non-JSON body is shown as-is.
fn proposal_action_error(
  action : String,
  status : Int32,
  body : String,
) -> String {
  "could not " +
  proposal_action_what(action) +
  " (HTTP " +
  status.to_string() +
  "): " +
  api_error(body)
}

///|
/// A transport failure's notice: `could not <what>: <message>` (no HTTP status).
fn proposal_network_error(action : String, message : String) -> String {
  "could not " + proposal_action_what(action) + ": " + message
}

// ---------------------------------------------------------------------------------------
// Requested-permissions formatting
// ---------------------------------------------------------------------------------------

///|
/// Whether a permissions object is empty under the manifest's capability grammar: empty/absent
/// `fs.read`/`fs.write`, `net.dns`/`net.connect`/`net.bind`,
/// `env.from_host`/`env.required_from_host` arrays, empty/absent `env.set` object and
/// `process.spawn` absent or false, with no unknown top-level or nested keys. An unknown key
/// counts as capability-bearing (matching the console's `permissions_empty`), so the UI never
/// labels a capability request "pure compute".
fn permissions_empty(json : Json) -> Bool {
  match json {
    Object(fields) => {
      for key, value in fields {
        if key == "fs" {
          match value {
            Object(sub) =>
              for sub_key, sub_value in sub {
                if sub_key != "read" && sub_key != "write" {
                  return false
                }
                match sub_value {
                  Array(items) => if items.length() > 0 { return false }
                  _ => return false
                }
              }
            _ => return false
          }
        } else if key == "net" {
          match value {
            Object(sub) =>
              for sub_key, sub_value in sub {
                if sub_key != "dns" && sub_key != "connect" && sub_key != "bind" {
                  return false
                }
                match sub_value {
                  Array(items) => if items.length() > 0 { return false }
                  _ => return false
                }
              }
            _ => return false
          }
        } else if key == "env" {
          match value {
            Object(sub) =>
              for sub_key, sub_value in sub {
                if sub_key == "from_host" || sub_key == "required_from_host" {
                  match sub_value {
                    Array(items) => if items.length() > 0 { return false }
                    _ => return false
                  }
                } else if sub_key == "set" {
                  match sub_value {
                    Object(values) => if values.length() > 0 { return false }
                    _ => return false
                  }
                } else {
                  return false
                }
              }
            _ => return false
          }
        } else if key == "process" {
          match value {
            Object(sub) =>
              for sub_key, sub_value in sub {
                if sub_key != "spawn" {
                  return false
                }
                match sub_value {
                  True => return false
                  False | Null => ()
                  _ => return false
                }
              }
            _ => return false
          }
        } else {
          // An unknown top-level capability key is capability-bearing even when its value is
          // empty: the person should see the request rather than a "pure compute" label.
          return false
        }
      }
      true
    }
    _ => false
  }
}

///|
/// The requested-capabilities summary: `"none (pure compute)"` when empty, otherwise the
/// compact requested-permissions JSON (a string, never `[object Object]`). No paths or secrets
/// beyond what the API already returned in this field.
fn permissions_text(json : Json) -> String {
  if permissions_empty(json) {
    "none (pure compute)"
  } else {
    json.stringify()
  }
}

// ---------------------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------------------

///|
/// One proposal row; missing or mistyped fields default so a partial answer still renders.
/// `requested_permissions` is formatted at parse time; `validation` counts as recorded when it
/// is a non-null JSON value (the API sends the parsed build record or `null`).
fn parse_tool_proposal(row : Json) -> ToolProposal {
  let permissions = match json_field(row, "requested_permissions") {
    Null => permissions_text(Json::object(Map::Map([])))
    value => permissions_text(value)
  }
  let validation = json_field(row, "validation")
  let has_validation = match validation {
    Null => false
    _ => true
  }
  {
    id: json_string(row, "id"),
    name: json_string(row, "name"),
    version: json_string(row, "version"),
    description: json_string(row, "description"),
    status: json_string(row, "status"),
    scope: json_string(row, "scope"),
    session_id: json_string(row, "session_id"),
    permissions,
    has_validation,
    created_at: time_field_text(row, "created_at"),
    activated_at: time_field_text(row, "activated_at"),
    revoked_at: time_field_text(row, "revoked_at"),
    served: json_bool(row, "served"),
  }
}

///|
/// `GET /api/tool-proposals`: `{"tools": [...]}` (newest first; a bare array is tolerated).
fn parse_tool_proposals(body : String) -> Array[ToolProposal] {
  let out : Array[ToolProposal] = []
  let data = parse_json(body)
  let rows : Array[Json] = match data {
    Array(items) => items
    Object(_) =>
      match json_field(data, "tools") {
        Array(items) => items
        _ => []
      }
    _ => []
  }
  for row in rows {
    out.push(parse_tool_proposal(row))
  }
  out
}

// ---------------------------------------------------------------------------------------
// Draft helpers: per-card grant scope and reject reason, addressable by card index
// ---------------------------------------------------------------------------------------

///|
fn replace_string_at(
  items : Array[String],
  index : Int32,
  value : String,
) -> Array[String] {
  let out : Array[String] = []
  for i, item in items {
    if i == index {
      out.push(value)
    } else {
      out.push(item)
    }
  }
  out
}

///|
fn string_at(items : Array[String], index : Int32, fallback : String) -> String {
  if index >= 0 && index < items.length() {
    items[index]
  } else {
    fallback
  }
}

///|
/// The old card index of a proposal id, or `-1` when the id was not in the previous list.
/// Drafts are carried by id, not by position, so a reload that changes statuses (or reorders
/// rows) never moves one card's chosen scope/reason onto another.
fn find_proposal_index(list : Array[ToolProposal], id : String) -> Int32 {
  for i, proposal in list {
    if proposal.id == id {
      return i
    }
  }
  -1
}

///|
/// Rebuild the per-card grant-scope drafts for a freshly loaded list, carrying an existing
/// draft for the same proposal id when it is still a valid scope, and defaulting new or
/// invalid ones (`session` when the proposal names a session, else `shared`).
fn proposal_carry_scopes(
  old_list : Array[ToolProposal],
  old_scopes : Array[String],
  new_list : Array[ToolProposal],
) -> Array[String] {
  let out : Array[String] = []
  for proposal in new_list {
    let old_index = find_proposal_index(old_list, proposal.id)
    let existing = if old_index >= 0 && old_index < old_scopes.length() {
      old_scopes[old_index]
    } else {
      ""
    }
    if existing == "session" || existing == "shared" {
      out.push(existing)
    } else {
      out.push(proposal_default_scope(proposal.session_id))
    }
  }
  out
}

///|
/// Rebuild the per-card reject-reason drafts for a freshly loaded list, carrying the typed
/// reason for the same proposal id and leaving new rows blank.
fn proposal_carry_reasons(
  old_list : Array[ToolProposal],
  old_reasons : Array[String],
  new_list : Array[ToolProposal],
) -> Array[String] {
  let out : Array[String] = []
  for proposal in new_list {
    let old_index = find_proposal_index(old_list, proposal.id)
    if old_index >= 0 && old_index < old_reasons.length() {
      out.push(old_reasons[old_index])
    } else {
      out.push("")
    }
  }
  out
}

// ---------------------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------------------

///|
/// Forget the Proposals view, its list and every in-flight/draft state (disconnect / token
/// rejection). The selection and other views are untouched.
fn App::reset_proposals_state(self : App) -> Unit {
  self.show_proposals.set(false)
  self.proposals.set([])
  self.proposals_loaded.set(false)
  self.proposals_loading.set(false)
  self.proposals_error.set("")
  self.proposal_acting.set("")
  self.proposal_scopes.val = []
  self.proposal_reasons.val = []
  self.proposal_pending.set(0)
  self.proposal_badge_polling.val = false
  self.proposal_refresh_pending.val = false
}

///|
/// How many proposals are still waiting for a person decision.
fn pending_proposal_count(list : Array[ToolProposal]) -> Int32 {
  let mut count = 0
  for proposal in list {
    if proposal.status == "pending" {
      count += 1
    }
  }
  count
}

///|
/// Refresh the sidebar pending badge while the Proposals view is closed. Opening the view
/// loads the full list (and its own count); a poll never refetches the list while the view is
/// open, so typed scopes/reasons survive. A 401 returns to the token form; other failures
/// leave the last count in place (the session list poll already raises the connection banner).
fn App::poll_proposal_badge(self : App) -> Unit {
  let token = self.token.get()
  if token == "" ||
    self.phase.get() != "ready" ||
    self.show_proposals.get() ||
    self.proposal_badge_polling.val {
    return
  }
  self.proposal_badge_polling.val = true
  request(
    "GET",
    "/api/tool-proposals",
    token,
    None,
    fn(status, body) {
      if self.token.get() != token {
        return
      }
      self.proposal_badge_polling.val = false
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.proposal_pending.set(
          pending_proposal_count(parse_tool_proposals(body)),
        )
      }
    },
    fn(_message) {
      if self.token.get() != token {
        return
      }
      self.proposal_badge_polling.val = false
    },
  )
}

///|
/// Open the Proposals view (closing Files/Tools/Projects, which share the right pane) and load
/// the proposal list. Opening is lazy: nothing is fetched until the person asks for the view.
fn App::open_proposals(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.close_registry_views()
  self.show_proposals.set(true)
  // Reopening starts from the card defaults; drafts typed during this viewing survive the
  // reloads that Refresh and a success on another card cause (carried by proposal id).
  self.proposal_scopes.val = []
  self.proposal_reasons.val = []
  // Refresh the toolhost's live state first so `served` is not stale (for example a managed
  // container that finished starting or died since the DB row was written), then load the
  // list from the refreshed state. If a toolhost refresh is already in flight, load_toolhost
  // marks this pending and that refresh's callback loads the list.
  self.load_toolhost(then_proposals=true)
}

///|
/// Reload Proposals after refreshing `GET /api/toolhost` (used by both the view's Refresh
/// button and a successful action), so `served` does not stay stale while the view is open.
/// If a toolhost refresh is already running, the callback reloads the list once it finishes.
fn App::refresh_proposals(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.proposals_loading.get() {
    return
  }
  self.load_toolhost(then_proposals=true)
}

///|
/// Called at the end of every terminal `load_toolhost` path: when the refresh was requested
/// for Proposals (or a concurrent open/refresh waited for it), load the list after the fresh
/// toolhost state is applied. A closed view simply clears the pending marker.
fn App::finish_proposal_toolhost_refresh(
  self : App,
  then_proposals : Bool,
) -> Unit {
  let wanted = then_proposals || self.proposal_refresh_pending.val
  self.proposal_refresh_pending.val = false
  if wanted && self.show_proposals.get() {
    self.load_proposals()
  }
}

///|
/// The sidebar's Proposals button: open the view, or close it when it is already open.
fn App::toggle_proposals(self : App) -> Unit {
  if self.show_proposals.get() {
    self.show_proposals.set(false)
    return
  }
  self.open_proposals()
}

///|
/// `GET /api/tool-proposals` — every proposal (all statuses, newest first). On success the
/// per-card drafts are reset to their defaults. A 401 goes back to the token form; anything
/// else is shown in `proposals_error` (the Refresh button retries). A background poll never
/// calls this, so typed reasons and chosen scopes survive while the view is open.
fn App::load_proposals(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.proposals_loading.get() {
    return
  }
  self.proposals_loading.set(true)
  self.proposals_error.set("")
  request(
    "GET",
    "/api/tool-proposals",
    token,
    None,
    fn(status, body) {
      if self.token.get() != token {
        return
      }
      self.proposals_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        let list = parse_tool_proposals(body)
        // Carry an in-progress draft by proposal id: a successful action on one card (or a
        // Refresh) reloads the list without wiping another pending card's chosen scope or
        // typed reason. New rows get their defaults; a card that became non-pending ignores
        // its old draft.
        let old_list = self.proposals.get()
        let new_scopes = proposal_carry_scopes(
          old_list,
          self.proposal_scopes.val,
          list,
        )
        let new_reasons = proposal_carry_reasons(
          old_list,
          self.proposal_reasons.val,
          list,
        )
        self.proposals.set(list)
        self.proposals_loaded.set(true)
        self.proposal_pending.set(pending_proposal_count(list))
        self.proposal_scopes.val = new_scopes
        self.proposal_reasons.val = new_reasons
        return
      }
      self.proposals_error.set(
        "could not load tool proposals (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.proposals_loading.set(false)
      self.proposals_error.set("could not load tool proposals: " + message)
    },
  )
}

///|
fn App::set_proposal_scope(self : App, index : Int32, value : String) -> Unit {
  if value != "session" && value != "shared" {
    return
  }
  self.proposal_scopes.val = replace_string_at(
    self.proposal_scopes.val,
    index,
    value,
  )
}

///|
fn App::set_proposal_reason(self : App, index : Int32, value : String) -> Unit {
  self.proposal_reasons.val = replace_string_at(
    self.proposal_reasons.val,
    index,
    value,
  )
}

///|
/// Record an action's success: clear the in-flight marker, announce it, and reload the list so
/// the card reflects the new status/scope/served facts. The list's own load keeps the notice.
fn App::proposal_action_ok(
  self : App,
  message : String,
  token : String,
) -> Unit {
  self.proposal_acting.set("")
  if self.token.get() != token {
    return
  }
  self.say(message, ok=true)
  // A successful action can change the served fact (for example granting a tool): refresh
  // toolhost state before reloading the list, so the card is not stale.
  self.refresh_proposals()
}

///|
/// Record an action's failure: clear the in-flight marker and show the console's sentence in
/// the notice. The list and the typed scope/reason are not reloaded, so a retry keeps them.
fn App::proposal_action_failed(
  self : App,
  message : String,
  token : String,
) -> Unit {
  self.proposal_acting.set("")
  if self.token.get() != token {
    return
  }
  self.notice.set(message)
}

///|
/// `POST /api/tool-proposals/{id}/grant {scope}` — grant the requested capabilities and
/// activate the tool. The scope comes from the card's `<select>` (`session` by default, or
/// `shared`); a proposal without a proposing session is always granted `shared`. Success
/// reloads the list and announces the grant; a refusal keeps the card, the chosen scope and
/// the reject reason, and shows the console's sentence.
fn App::grant_proposal(self : App, index : Int32) -> Unit {
  let token = self.token.get()
  if token == "" || self.proposal_acting.get() != "" {
    return
  }
  let list = self.proposals.get()
  if index < 0 || index >= list.length() {
    return
  }
  let proposal = list[index]
  if proposal.status != "pending" {
    return
  }
  let chosen = string_at(
    self.proposal_scopes.val,
    index,
    proposal_default_scope(proposal.session_id),
  )
  let scope = if proposal.session_id == "" {
    "shared"
  } else {
    normalize_grant_scope(chosen)
  }
  let label = proposal_label(proposal)
  self.proposal_acting.set(proposal_acting_key("grant", proposal.id))
  self.clear_notice()
  request(
    "POST",
    "/api/tool-proposals/" + encode_component(proposal.id) + "/grant",
    token,
    Some(grant_body(scope)),
    fn(status, body) {
      if status == 401 {
        self.proposal_acting.set("")
        if self.token.get() == token {
          self.reject_token()
        }
        return
      }
      if status == 200 {
        self.proposal_action_ok(
          "granted capabilities for " + label + " (" + scope + " scope)",
          token,
        )
        return
      }
      self.proposal_action_failed(
        proposal_action_error("grant", status, body),
        token,
      )
    },
    fn(message) {
      self.proposal_action_failed(
        proposal_network_error("grant", message),
        token,
      )
    },
  )
}

///|
/// `POST /api/tool-proposals/{id}/reject` — reject a pending proposal. A non-blank reason is
/// sent in the body (and recorded by the console); a blank one sends `{}`. Success reloads the
/// list and announces the rejection; a refusal keeps the typed reason and shows the error.
fn App::reject_proposal(self : App, index : Int32) -> Unit {
  let token = self.token.get()
  if token == "" || self.proposal_acting.get() != "" {
    return
  }
  let list = self.proposals.get()
  if index < 0 || index >= list.length() {
    return
  }
  let proposal = list[index]
  if proposal.status != "pending" {
    return
  }
  let reason = string_at(self.proposal_reasons.val, index, "")
  let label = proposal_label(proposal)
  self.proposal_acting.set(proposal_acting_key("reject", proposal.id))
  self.clear_notice()
  request(
    "POST",
    "/api/tool-proposals/" + encode_component(proposal.id) + "/reject",
    token,
    Some(reject_body(reason)),
    fn(status, body) {
      if status == 401 {
        self.proposal_acting.set("")
        if self.token.get() == token {
          self.reject_token()
        }
        return
      }
      if status == 200 {
        self.proposal_action_ok("rejected " + label, token)
        return
      }
      self.proposal_action_failed(
        proposal_action_error("reject", status, body),
        token,
      )
    },
    fn(message) {
      self.proposal_action_failed(
        proposal_network_error("reject", message),
        token,
      )
    },
  )
}

///|
/// The in-flight key for one action: `<action>:<id>`. It both disables the controls while a
/// request runs and lets only the clicked button say what it is doing (`Granting…` /
/// `Rejecting…` / `Revoking…`), not its sibling.
fn proposal_acting_key(action : String, id : String) -> String {
  action + ":" + id
}

///|
/// `POST /api/tool-proposals/{id}/revoke {}` — revoke an active tool (its active artifacts are
/// removed by the console). Success reloads the list and announces the revocation; a refusal
/// keeps the card and shows the error.
fn App::revoke_proposal(self : App, index : Int32) -> Unit {
  let token = self.token.get()
  if token == "" || self.proposal_acting.get() != "" {
    return
  }
  let list = self.proposals.get()
  if index < 0 || index >= list.length() {
    return
  }
  let proposal = list[index]
  if proposal.status != "active" {
    return
  }
  let label = proposal_label(proposal)
  self.proposal_acting.set(proposal_acting_key("revoke", proposal.id))
  self.clear_notice()
  request(
    "POST",
    "/api/tool-proposals/" + encode_component(proposal.id) + "/revoke",
    token,
    Some(revoke_body()),
    fn(status, body) {
      if status == 401 {
        self.proposal_acting.set("")
        if self.token.get() == token {
          self.reject_token()
        }
        return
      }
      if status == 200 {
        self.proposal_action_ok("revoked " + label, token)
        return
      }
      self.proposal_action_failed(
        proposal_action_error("revoke", status, body),
        token,
      )
    },
    fn(message) {
      self.proposal_action_failed(
        proposal_network_error("revoke", message),
        token,
      )
    },
  )
}

// ---------------------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------------------

///|
/// The pending card's grant-scope `<select>`: `session` (the default when the proposal names a
/// proposing session) and `shared`; a proposal with no proposing session only offers `shared`.
/// Built through `jsx` (luna has no select factory); its `change` handler lives on the wrapping
/// row, since change events bubble.
fn proposal_scope_select(
  app : App,
  index : Int32,
  proposal : ToolProposal,
) -> DomNode {
  let chosen = fn() {
    string_at(
      app.proposal_scopes.val,
      index,
      proposal_default_scope(proposal.session_id),
    )
  }
  // A proposal without a proposing session has no session option and is always granted
  // shared, even if an old draft somewhere still said session.
  let effective = fn() {
    if proposal.session_id == "" {
      "shared"
    } else {
      normalize_grant_scope(chosen())
    }
  }
  let busy = fn() {
    app.proposal_acting.get() != "" || app.proposals_loading.get()
  }
  let options : Array[DomNode] = []
  if proposal.session_id != "" {
    options.push(
      jsx(
        "option",
        [
          ("value", attr_static("session")),
          ("selected", attr_dynamic_bool(fn() { effective() == "session" })),
        ],
        [text("session (this session)")],
      ),
    )
  }
  options.push(
    jsx(
      "option",
      [
        ("value", attr_static("shared")),
        ("selected", attr_dynamic_bool(fn() { effective() == "shared" })),
      ],
      [text("shared (all sessions)")],
    ),
  )
  jsx(
    "select",
    [
      ("id", attr_static("proposal-scope-" + index.to_string())),
      ("class", attr_static(proposal_scope_class())),
      ("aria-label", attr_static("Grant scope")),
      ("disabled", attr_dynamic_bool(busy)),
      ("value", attr_dynamic(effective)),
    ],
    options,
  )
}

///|
/// One proposal card. Pending cards carry the grant-scope select, the optional reject reason
/// and **Grant capabilities** / **Reject**; active cards carry the served fact and **Revoke**;
/// rejected and revoked cards are read-only facts. Every field is rendered as text; the
/// requested-permissions summary is the compact JSON string (or "none (pure compute)").
/// The card is rebuilt by the list's `for_each` on a reload, while its labels, disabled
/// states, scope choice and reason value update in place through signals and the draft Refs.
fn proposal_card(app : App, index : Int32, proposal : ToolProposal) -> DomNode {
  let acting = fn() { app.proposal_acting.get() }
  let busy = fn() { acting() != "" || app.proposals_loading.get() }
  let acting_grant = fn() {
    acting() == proposal_acting_key("grant", proposal.id)
  }
  let acting_reject = fn() {
    acting() == proposal_acting_key("reject", proposal.id)
  }
  let acting_revoke = fn() {
    acting() == proposal_acting_key("revoke", proposal.id)
  }
  let reason_value = fn() { string_at(app.proposal_reasons.val, index, "") }
  let status = proposal_status_text(proposal.status)
  let children : Array[DomNode] = []
  children.push(
    div(class=proposal_head_class()) <| [
      span(class=proposal_name_class()) <| [
        text(proposal.name),
      ],
      span(class=proposal_version_class()) <| [
        text("v" + proposal.version),
      ],
      span(
        id="proposal-status-" + index.to_string(),
        class=proposal_status_class(status),
      ) <| [
        text(status),
      ],
    ],
  )
  if proposal.description != "" {
    children.push(
      p(class=proposal_description_class()) <| [
        text(proposal.description),
      ],
    )
  }
  let facts : Array[DomNode] = []
  facts.push(
    span(
      id="proposal-session-" + index.to_string(),
      class=proposal_fact_class(),
    ) <| [
      text(proposal_session_text(proposal.session_id)),
    ],
  )
  if proposal.status == "pending" {
    facts.push(
      div(
        class=proposal_scope_row_class(),
        on=events().change(fn(ev) {
          let value = ev.target().as_any()._get("value").to_string()
          app.set_proposal_scope(index, value)
        }),
      ) <| [
        label(
          for_="proposal-scope-" + index.to_string(),
          class=proposal_label_class(),
        ) <| [
          text("Grant scope"),
        ],
        proposal_scope_select(app, index, proposal),
      ],
    )
  } else {
    facts.push(
      span(
        id="proposal-scope-label-" + index.to_string(),
        class=proposal_fact_class(),
      ) <| [
        text(
          "scope: " + proposal_scope_label(proposal.scope, proposal.session_id),
        ),
      ],
    )
  }
  children.push(div(class=proposal_facts_class()) <| facts)
  children.push(
    p(class=proposal_permissions_line_class()) <| [
      text("requested capabilities: "),
      span(
        id="proposal-permissions-" + index.to_string(),
        class=proposal_permissions_class(),
      ) <| [
        text(proposal.permissions),
      ],
    ],
  )
  let meta : Array[DomNode] = [
    span(
      id="proposal-validation-" + index.to_string(),
      class=proposal_fact_class(),
    ) <| [
      text(proposal_validation_text(proposal.has_validation)),
    ],
  ]
  let times = proposal_times_text(proposal)
  if times != "" {
    meta.push(
      span(
        id="proposal-times-" + index.to_string(),
        class=proposal_fact_class(),
      ) <| [
        text(times),
      ],
    )
  }
  children.push(div(class=proposal_facts_class()) <| meta)
  if proposal.status == "active" {
    children.push(
      p(
        id="proposal-served-" + index.to_string(),
        class=proposal_served_class(proposal.served),
      ) <| [
        text(proposal_served_text(proposal.served)),
      ],
    )
  }
  if proposal.status == "pending" {
    children.push(
      div(class=proposal_actions_class()) <| [
        input(
          id="proposal-reason-" + index.to_string(),
          class=proposal_reason_class(),
          type_="text",
          placeholder="Optional reason for rejecting",
          on=events().input(fn(ev) {
            app.set_proposal_reason(
              index,
              ev.target().as_any()._get("value").to_string(),
            )
          }),
          dyn_attrs=[
            ("value", attr_dynamic(reason_value)),
            ("disabled", attr_dynamic_bool(busy)),
            (
              "aria-label",
              attr_static("Optional reject reason for " + proposal.name),
            ),
          ],
        ),
        action_button(
          "proposal-grant-" + index.to_string(),
          proposal_grant_class(),
          fn() {
            action_label(acting_grant(), "Grant capabilities", "Granting…")
          },
          busy,
          fn() { app.grant_proposal(index) },
          title=fn() {
            "Grant the requested capabilities to this tool (no quality judgement)"
          },
        ),
        action_button(
          "proposal-reject-" + index.to_string(),
          proposal_reject_class(),
          fn() { action_label(acting_reject(), "Reject", "Rejecting…") },
          busy,
          fn() { app.reject_proposal(index) },
          title=fn() {
            "Deny the capability request; the proposal is not activated"
          },
        ),
      ],
    )
  } else if proposal.status == "active" {
    children.push(
      div(class=proposal_actions_class()) <| [
        action_button(
          "proposal-revoke-" + index.to_string(),
          proposal_revoke_class(),
          fn() { action_label(acting_revoke(), "Revoke", "Revoking…") },
          busy,
          fn() { app.revoke_proposal(index) },
          title=fn() {
            "Revoke this active tool: its active artifacts are removed and it is not served"
          },
        ),
      ],
    )
  }
  list_card(
    "proposal-" + index.to_string(),
    proposal_card_class(status),
    proposal.name,
    [("data-id", proposal.id), ("data-status", proposal.status)],
    children,
  )
}

///|
/// The right pane's Tool proposals view: header (count, Refresh, Close), the Freehand hint,
/// loading/empty/error/list states and the proposal cards. The session list, notice and
/// connection banner stay around it. No polling happens here; every proposal signal is read
/// inside a `text_dyn`/`show`/`for_each`/`attr_dynamic*` callback so a load, a refresh or an
/// action patches the same `#proposals-view` root instead of rebuilding the page. A card's
/// scope and reason drafts live in Refs, so the chosen scope and typed reason survive acting,
/// loading and session-poll updates; a refreshed list rebuilds cards that re-prefill from the
/// Refs by proposal id.
fn proposals_view(app : App) -> DomNode {
  let list = fn() { app.proposals.get() }
  let loading = fn() { app.proposals_loading.get() }
  let loaded = fn() { app.proposals_loaded.get() }
  let error = fn() { app.proposals_error.get() }
  let acting = fn() { app.proposal_acting.get() }
  let busy = fn() { acting() != "" || loading() }
  let has_rows = fn() { list().length() > 0 }
  let actions : Array[DomNode] = [
    action_button(
      "proposals-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      busy,
      fn() { app.refresh_proposals() },
    ),
    action_button(
      "proposals-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_proposals.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "Tool proposals",
      "proposals-count",
      fn() { list().length().to_string() },
      actions,
    ),
    p(id="proposals-hint", class=proposal_hint_class()) <| [
      text(proposals_hint_text()),
    ],
    dynamic_hint(
      "proposals-error",
      proposal_notice_class(),
      fn() { error() != "" },
      error,
    ),
    dynamic_hint(
      "proposals-loading",
      proposal_hint_class(),
      fn() { error() == "" && ((loading() && !has_rows()) || !loaded()) },
      fn() { "Loading tool proposals…" },
    ),
    dynamic_hint(
      "proposals-empty",
      proposal_hint_class(),
      fn() { error() == "" && loaded() && !has_rows() && !loading() },
      proposals_empty_text,
    ),
    card_list(
      "proposals",
      proposal_list_class(),
      fn() { error() == "" && loaded() && has_rows() },
      list,
      fn(proposal, index) { proposal_card(app, index, proposal) },
    ),
  ]
  pane_frame("proposals-view", "files-view " + proposal_view_class(), children)
}
