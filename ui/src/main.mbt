///|
/// Limes console — the luna.mbt front end, wired to the limes-console JSON API.
///
/// The page asks for the console's bearer token once, keeps it in `sessionStorage` (never
/// in the URL, never in `localStorage`) and then talks to `/api/*` with
/// `Authorization: Bearer …`:
///
/// - `GET  /api/sessions`                       the list on the left;
/// - `GET  /api/sessions/{id}/events?since=N`   the timeline on the right, polled by the
///                                              absolute `seq` it has already seen;
/// - `POST /api/sessions`                       start a session from the New form;
/// - `DELETE /api/sessions/{id}`                stop and forget the selected session;
/// - `POST /api/sessions/{id}/messages`         one line to the agent's inbox;
/// - `POST /api/sessions/{id}/stop`             ask the host to stop the running command;
/// - `GET  /api/tools`                          the read-only Tool artifacts panel, fetched lazily
///                                              on first open (a 404 from an older console is
///                                              reported as unsupported, not as a failure).
///
/// Two actions can fail in ways the page must not disguise: a deployment with no launcher
/// answers `501` to both starting and deleting a session (that is the read-only default, not
/// a broken network), and `403`/`409`/`400` answers carry the console's own `{"error": "…"}`
/// sentence, which is shown verbatim.
///
/// A 401 sends the page back to the token form: the token is a shared console secret, and
/// nothing is guessed when it goes stale.
///
/// Nothing here decides anything: it shows what the runtime recorded and forwards what a
/// person asks for. The model never sees this.
///
/// HTTP note: the calls are `mizchi/js_web/http`'s `fetch` driven by `@js.run_async`, not
/// luna's `Window::fetch` — both end in the same browser `fetch`, but the `http` module's
/// version takes a plain `Map` of headers and returns a `Response` with `status`/`ok`
/// fields, which is exactly what this page needs. The whole request is one async call whose
/// continuation sets signals; no state machine leaks into the rendering code.
using @element {
  div,
  section,
  ul,
  li,
  h1,
  h2,
  p,
  span,
  button,
  input,
  textarea,
  details,
  summary,
  pre,
  text,
  label,
  img,
  jsx,
  render_to,
  events,
  attr_static,
  attr_dynamic,
  attr_dynamic_bool,
  attr_dynamic_opt,
  text_dyn,
  show,
  for_each,
  fragment,
  type AttrValue,
  type DomNode,
}

///|
using @resource {signal, effect}

///|
/// How often the open session's timeline is polled, in milliseconds.
let poll_ms : Int32 = 1500

///|
/// How often the open session's facts (status, turns, spend, summary, diagnostics) are
/// refreshed while it is running. Slower than the timeline: the list and the header do not
/// need a repaint every tick, and a running session's facts change on the scale of turns.
let facts_poll_ms : Int32 = 3000

///|
/// How often the session list is refreshed. New sessions can appear from another tab or the
/// CLI, and a row's status/turns/spend change as its session runs; without this the sidebar
/// freezes at whatever it showed when the page connected.
let list_poll_ms : Int32 = 5000

///|
/// How close to its last row a scrolled timeline counts as "following the end", in pixels: a
/// repaint at or below this distance is carried to the newest event, and one further up is
/// held in place. Bigger than a wheel step, so a person who scrolled up even once is not
/// yanked back.
let scroll_slack : Int32 = 40

///|
/// One row of `GET /api/sessions`.
struct SessionInfo {
  id : String
  status : String
  turns : Int32
  task : String
  cost_usd : Double
}

///|
/// `GET /api/sessions/{id}`: the session's counters and the model's closing summary.
struct Subtask {
  kind : String
  harness : String
  state : String
}

///|
/// One row of `subtasks` from the session ledger: which loop approached a delegated task.
/// A `shell` task has no harness of its own ("" here).
struct SessionDetail {
  running : Bool
  status : String
  turns : Int32
  cost_usd : Double
  summary : String
  harness : String
  subtasks : Array[Subtask]
  /// Which launch backend owns the session: `"local"`, `"k8s"`, or `""` when the console
  /// did not launch it (a CLI/foreign session, or an old console that omits the field).
  backend : String
  /// Capability flags the console derived for this session (from its `capabilities` object).
  /// A missing `capabilities` object means "all enabled", matching the UI's behaviour before
  /// these fields existed; when the object is present its booleans are read verbatim.
  send_message : Bool
  stop_command : Bool
  stop_session : Bool
  /// `model: <base> (<style>)` for a console-launched session whose launch record carries an
  /// endpoint; "" when the console did not launch it or the record predates the field.
  endpoint : String
  /// P1b: the saved project a session was created from ("" for sessions without one, or a
  /// console that omits the field). Shown as a tag in the detail pane.
  project_id : String
  /// Whether the API sent a failure-diagnostic block (a failed Kubernetes Pod or a local
  /// non-zero exit). The arrays below are already bounded by the console (at most 10 events).
  has_diagnostics : Bool
  failure_header : String
  failure_containers : Array[String]
  failure_events : Array[String]
}

///|
/// One row of `GET /api/sessions/{id}/events`.
struct TimelineEvent {
  seq : Int32
  kind : String
  detail : String
}

///|
/// One row of `GET /api/tools`: the metadata of a tool artifact in the console's MCP registry.
/// It carries no URL, credential or path; the panel renders only these fields, and the JSON
/// blocks (`input_schema`, `permissions`) as compact text, never as HTML.
struct ToolArtifact {
  name : String
  version : String
  description : String
  runtime : String
  input_schema : Json
  permissions : Json
  source_sha256 : String
  wasm_sha256 : String
  /// `"shared"` or `"session"`; the badge's class suffix follows the API's word.
  visibility : String
  server : String
  /// `None` = the API sent `null` (every session), `Some([])` = nobody, `Some(ids)` = those
  /// session ids only. A missing or mistyped field is `None`, the same as `null`.
  allowed_sessions : Array[String]?
}

///|
/// The page's state. Signals drive one root effect that re-renders the screen whenever any
/// of them changes; the `Ref`s are things that must not trigger a render (the draft text,
/// the polling handle, the last `seq` the timeline has seen).
struct App {
  el : @doc.Element
  token : @resource.Signal[String]
  phase : @resource.Signal[String]
  sessions : @resource.Signal[Array[SessionInfo]]
  selected : @resource.Signal[String]
  events : @resource.Signal[Array[TimelineEvent]]
  detail : @resource.Signal[String]
  meta : @resource.Signal[SessionDetail?]
  notice : @resource.Signal[String]
  /// Which of the two colours the `notice` line is shown in. `notice` alone cannot say it: a
  /// confirmation ("queued for the agent's next turn", "started s1", "stopped s1") and a refusal
  /// ("could not send …") read alike as text, and the stylesheet's default `.notice` colour is
  /// the error red. Confirmations say "started"/"stopped"/"stop requested"/"queued"; everything
  /// else the page reports is a failure or a hint.
  notice_ok : @resource.Signal[Bool]
  /// Background-poll health, shown as a non-blocking banner instead of the action `notice`:
  /// "console unreachable — retrying" while a silent list/facts/events poll fails, cleared by
  /// the next successful poll response. The current data stays on screen meanwhile.
  connection : @resource.Signal[String]
  /// The Tool artifacts panel. `show_tools` swaps the right pane from the selected session's
  /// detail/composer to the read-only registry view. The fetch is lazy on first open, and
  /// `tools_loaded` (a successful or 404 load completed) is what stops a reopen from
  /// refetching; `tools_loading` is true only while a request is in flight. `tools_error`
  /// carries any non-401 failure text, and `tools_unsupported` records a 404 from an older
  /// console that has no `/api/tools`.
  show_tools : @resource.Signal[Bool]
  tools : @resource.Signal[Array[ToolArtifact]]
  tools_loaded : @resource.Signal[Bool]
  tools_loading : @resource.Signal[Bool]
  tools_error : @resource.Signal[String]
  tools_unsupported : @resource.Signal[Bool]
  /// The inline New-session form is open, and its task/model drafts (a `Ref`: typing does not
  /// repaint). `creating` is a signal because the Create/Cancel buttons must render disabled
  /// while the request is in flight.
  new_open : @resource.Signal[Bool]
  new_task : Ref[String]
  new_model : Ref[String]
  creating : @resource.Signal[Bool]
  /// `GET /api/host` capability: `host_files` is whether this console can serve session file
  /// sources; `host_loaded` says the first answer arrived (before that, files are treated as
  /// off so no file endpoint is ever called speculatively). P2 adds `host_bridge` (the loopback
  /// bridge URL/token, kept in memory only) and `host_bridge_note` (the fact shown when the
  /// console has no usable bridge); neither the URL nor the token is ever rendered.
  host_files : @resource.Signal[Bool]
  host_loaded : @resource.Signal[Bool]
  host_bridge : @resource.Signal[BridgeInfo?]
  host_bridge_note : @resource.Signal[String]
  /// P2 Open a folder… (New form): the snapshot grant being confirmed, in-flight flags, the
  /// progress/error lines, and a sequence number that invalidates late picker/upload callbacks.
  folder_grant : @resource.Signal[FolderGrant?]
  folder_busy : @resource.Signal[Bool]
  folder_uploading : @resource.Signal[Bool]
  folder_progress : @resource.Signal[String]
  folder_error : @resource.Signal[String]
  folder_seq : Ref[Int32]
  /// P2 Save to folder… (Files view): whether the inline panel is open, its candidates (with
  /// the person's checkbox state), the destination grant, overwrite warning/confirmation state,
  /// result/error facts, and the candidate-loading accumulators. `save_seq` drops late answers
  /// after a cancel/close/session switch.
  save_open : @resource.Signal[Bool]
  save_candidates : @resource.Signal[Array[SaveCandidate]]
  save_loading : @resource.Signal[Bool]
  save_picking : @resource.Signal[Bool]
  save_busy : @resource.Signal[Bool]
  save_grant : @resource.Signal[BridgeGrant?]
  save_destination : @resource.Signal[String]
  save_warning : @resource.Signal[String]
  save_force : @resource.Signal[Bool]
  save_error : @resource.Signal[String]
  save_result : @resource.Signal[String]
  save_seq : Ref[Int32]
  save_load_pending : Ref[Int32]
  save_load_artifacts : Ref[Array[ArtifactInfo]]
  save_load_changed : Ref[Array[String]]
  save_load_error : Ref[String]
  /// Files picked in the New form (uploaded on Create), the "Uploading… n/N" line, and the
  /// explicit "Run commands" choice. Attaching files never ticks or locks the checkbox; the
  /// person must tick it before a file session can be created, and removing the last file
  /// resets it to off (fail-closed).
  staged : @resource.Signal[Array[StagedFile]]
  upload_progress : @resource.Signal[String]
  new_allow_shell : @resource.Signal[Bool]
  /// Human-channel attachments in the message composer (P1a): files chosen for the running
  /// session, their two-step upload + `POST /human-files` state, and the session's attached
  /// files list. `human_batch_*` are per-batch accumulators for the final notice (not signals).
  human_staged : @resource.Signal[Array[HumanStaged]]
  human_attaching : @resource.Signal[Bool]
  human_progress : @resource.Signal[String]
  human_files : @resource.Signal[Array[HumanFileInfo]]
  human_batch_attached : Ref[Int32]
  human_batch_last : Ref[String]
  human_batch_error : Ref[String]
  /// P1b: New-session repository/project source modes (mutually exclusive with attached files).
  /// The URL/ref are Refs (typing does not repaint); `new_repo_selected` flips only when the URL
  /// becomes non-empty/empty so the source hint, Create state and project select repaint.
  new_repo_url : Ref[String]
  new_repo_ref : Ref[String]
  new_repo_selected : @resource.Signal[Bool]
  new_project : @resource.Signal[String]
  /// The Projects view and its records; `project_*` are the create form's drafts (Refs).
  show_projects : @resource.Signal[Bool]
  projects : @resource.Signal[Array[ProjectInfo]]
  projects_loaded : @resource.Signal[Bool]
  projects_loading : @resource.Signal[Bool]
  projects_error : @resource.Signal[String]
  project_name : Ref[String]
  project_url : Ref[String]
  project_ref : Ref[String]
  project_instructions : Ref[String]
  project_saving : @resource.Signal[Bool]
  /// ADR 0033 Phase 1: model-proposed tools. `show_proposals` swaps the right pane for the
  /// person Proposals view (separate from the read-only Tools artifacts panel); the list is
  /// loaded lazily on open/refresh and after each grant/reject/revoke. `proposal_scopes` and
  /// `proposal_reasons` hold per-card drafts (Refs: typing does not repaint, and a repaint from
  /// the session polls rebuilds the inputs from them); `proposal_acting` is the
  /// `<action>:<id>` key of the action in flight, so the controls disable and only the clicked
  /// button says what it is doing.
  show_proposals : @resource.Signal[Bool]
  proposals : @resource.Signal[Array[ToolProposal]]
  proposals_loaded : @resource.Signal[Bool]
  proposals_loading : @resource.Signal[Bool]
  proposals_error : @resource.Signal[String]
  proposal_scopes : Ref[Array[String]]
  proposal_reasons : Ref[Array[String]]
  proposal_acting : @resource.Signal[String]
  /// ADR 0035 (v0.21.0): person-managed registries. Four right-pane views (Providers, MCP
  /// servers, Skills, Toolhost) share the pane with Tools/Files/Projects/Proposals and are
  /// loaded lazily on open (and on Refresh/after an action). `*_acting` is the in-flight
  /// action key (`"save"`, `"delete:<name>"`, `"default:<name>"`, `"import"`,
  /// `"start"|"stop"|"restart"`) so the controls disable and the clicked button says what it
  /// is doing; `*_form_open`/`*_editing` drive the add/edit forms; the form drafts are Refs
  /// (typing does not repaint) and never hold a secret after the form closes.
  show_providers : @resource.Signal[Bool]
  providers : @resource.Signal[Array[ProviderInfo]]
  providers_loaded : @resource.Signal[Bool]
  providers_loading : @resource.Signal[Bool]
  providers_error : @resource.Signal[String]
  provider_acting : @resource.Signal[String]
  provider_form_open : @resource.Signal[Bool]
  provider_editing : @resource.Signal[String]
  provider_name : Ref[String]
  provider_base : Ref[String]
  provider_style : Ref[String]
  provider_key : Ref[String]
  provider_make_default : @resource.Signal[Bool]
  show_mcp : @resource.Signal[Bool]
  mcp_servers : @resource.Signal[Array[McpServerInfo]]
  mcp_loaded : @resource.Signal[Bool]
  mcp_loading : @resource.Signal[Bool]
  mcp_error : @resource.Signal[String]
  mcp_acting : @resource.Signal[String]
  mcp_form_open : @resource.Signal[Bool]
  mcp_editing : @resource.Signal[String]
  mcp_name : Ref[String]
  mcp_url : Ref[String]
  mcp_auth_header : Ref[String]
  mcp_key : Ref[String]
  mcp_tools : Ref[String]
  mcp_sessions_text : Ref[String]
  mcp_enabled : @resource.Signal[Bool]
  show_skills : @resource.Signal[Bool]
  skills : @resource.Signal[Array[SkillInfo]]
  skills_loaded : @resource.Signal[Bool]
  skills_loading : @resource.Signal[Bool]
  skills_error : @resource.Signal[String]
  skills_acting : @resource.Signal[String]
  skill_url : Ref[String]
  skill_ref : Ref[String]
  skill_name : Ref[String]
  show_toolhost : @resource.Signal[Bool]
  toolhost : @resource.Signal[ToolhostInfo?]
  toolhost_loaded : @resource.Signal[Bool]
  toolhost_loading : @resource.Signal[Bool]
  toolhost_error : @resource.Signal[String]
  toolhost_acting : @resource.Signal[String]
  /// P1b repo actions in the Files view: the optional push branch draft and in-flight flags.
  push_branch : Ref[String]
  pushing : @resource.Signal[Bool]
  patch_exporting : @resource.Signal[Bool]
  /// The session Files view (Sources | Workspace | Outputs | Diff). `files_session` is the id
  /// whose data may be applied — a late answer for a session the person already left is
  /// dropped — and `files_tab_user` records whether the person chose a tab, so an empty
  /// Sources answer only auto-switches to Workspace when the default is still in charge.
  show_files : @resource.Signal[Bool]
  files_tab : @resource.Signal[String]
  files_session : @resource.Signal[String]
  files_error : @resource.Signal[String]
  files_loading : @resource.Signal[Bool]
  sources : @resource.Signal[Array[SourceInfo]]
  sources_loaded : @resource.Signal[Bool]
  workspace : @resource.Signal[WorkspaceTree?]
  workspace_loaded : @resource.Signal[Bool]
  artifacts : @resource.Signal[Array[ArtifactInfo]]
  artifacts_loaded : @resource.Signal[Bool]
  diff_text : @resource.Signal[String]
  diff_loaded : @resource.Signal[Bool]
  preview : @resource.Signal[PreviewState]
  /// The object URL behind an image preview, so switching/closing can revoke it.
  preview_url : Ref[String]
  files_tab_user : Ref[Bool]
  /// The Delete button's two-step confirmation. `delete_timer` is the 3 s timer that puts it
  /// back to "Delete"; `deleting` disables it while the DELETE is in flight.
  confirm_delete : @resource.Signal[Bool]
  deleting : @resource.Signal[Bool]
  delete_timer : Ref[@js.Timer?]
  token_draft : Ref[String]
  draft : Ref[String]
  last_seq : Ref[Int32]
  poll : Ref[@js.Timer?]
  polling : Ref[Bool]
  facts_poll : Ref[@js.Timer?]
  list_poll : Ref[@js.Timer?]
  list_polling : Ref[Bool]
  /// The id whose detail was on screen at the last repaint. A change means the person just
  /// picked another session, so the detail pane may start at the top instead of preserving
  /// the previous session's scroll position.
  shown_selected : Ref[String]
  /// Element id to focus after the next repaint. Used when the focused control is replaced
  /// by a different one (opening the New form, returning to the token form).
  focus_after : Ref[String]
}

// ---------------------------------------------------------------------------------------
// JSON helpers. The console's rows are small and fixed; hand-reading them keeps the UI free
// of a serialization dependency.
// ---------------------------------------------------------------------------------------

///|
fn json_string(data : Json, key : String) -> String {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(String(s)) => s
        Some(Number(n, ..)) => n.to_int().to_string()
        _ => ""
      }
    _ => ""
  }
}

///|
fn json_int(data : Json, key : String) -> Int32 {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(Number(n, ..)) => n.to_int()
        _ => 0
      }
    _ => 0
  }
}

///|
fn json_double(data : Json, key : String) -> Double {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(Number(n, ..)) => n
        _ => 0.0
      }
    _ => 0.0
  }
}

///|
fn json_bool(data : Json, key : String) -> Bool {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(True) => true
        _ => false
      }
    _ => false
  }
}

///|
fn parse_json(body : String) -> Json {
  @json.parse(body) catch {
    _ => Json::null()
  }
}

///|
/// The `{"error": "..."}` every console error response carries, falling back to the body.
fn api_error(body : String) -> String {
  let message = json_string(parse_json(body), "error")
  if message != "" {
    message
  } else {
    body
  }
}

///|
fn parse_sessions(body : String) -> Array[SessionInfo] {
  let out : Array[SessionInfo] = []
  match parse_json(body) {
    Array(items) =>
      for row in items {
        out.push({
          id: json_string(row, "session"),
          status: json_string(row, "status"),
          turns: json_int(row, "turns"),
          task: json_string(row, "task"),
          cost_usd: json_double(row, "cost_usd"),
        })
      }
    _ => ()
  }
  out
}

///|
/// An object-valued field, defaulting to `{}` when it is missing or not an object. The tool
/// metadata's `inputSchema` and `permissions` are rendered as compact JSON, so a bad or absent
/// value still shows `{}` instead of an empty block.
fn json_object_or_empty(data : Json, key : String) -> Json {
  let value = json_field(data, key)
  match value {
    Object(_) => value
    _ => Json::object(Map::Map([]))
  }
}

///|
/// `allowedSessions` as the API sends it: `None` for `null` (or a missing or mistyped field,
/// which means every session), `Some([])` for an explicit empty list (nobody), `Some(ids)`
/// otherwise. Non-string entries are skipped so one malformed id does not blank the card.
fn parse_allowed_sessions(data : Json, key : String) -> Array[String]? {
  match json_field(data, key) {
    Array(items) => {
      let out : Array[String] = []
      for item in items {
        match item {
          String(id) => out.push(id)
          _ => ()
        }
      }
      Some(out)
    }
    _ => None
  }
}

///|
/// `GET /api/tools`: the metadata of the console's registered tool artifacts.
///
/// Reading is tolerant like the rest of the page: a missing or mistyped string field is `""`,
/// a missing or mistyped `inputSchema`/`permissions` is `{}`, `allowedSessions` that is absent
/// or not an array is `None` (every session), and a missing `tools` array is an empty list.
/// The API carries no URLs, tokens or paths; the panel renders only what is here, as text.
fn parse_tools(body : String) -> Array[ToolArtifact] {
  let out : Array[ToolArtifact] = []
  let data = parse_json(body)
  match data {
    Object(_) =>
      match json_field(data, "tools") {
        Array(items) =>
          for row in items {
            out.push({
              name: json_string(row, "name"),
              version: json_string(row, "version"),
              description: json_string(row, "description"),
              runtime: json_string(row, "runtime"),
              input_schema: json_object_or_empty(row, "inputSchema"),
              permissions: json_object_or_empty(row, "permissions"),
              source_sha256: json_string(row, "sourceSha256"),
              wasm_sha256: json_string(row, "wasmSha256"),
              visibility: json_string(row, "visibility"),
              server: json_string(row, "server"),
              allowed_sessions: parse_allowed_sessions(row, "allowedSessions"),
            })
          }
        _ => ()
      }
    _ => ()
  }
  out
}

///|
/// The `subtasks` array of a session detail, as the API sends it. A missing array is an
/// empty list: an old console against a new UI, or the other way round, still renders.
fn parse_subtasks(data : Json) -> Array[Subtask] {
  let out : Array[Subtask] = []
  match data {
    Object(m) =>
      match m.get("subtasks") {
        Some(Array(items)) =>
          for row in items {
            out.push({
              kind: json_string(row, "kind"),
              harness: json_string(row, "harness"),
              state: json_string(row, "state"),
            })
          }
        _ => ()
      }
    _ => ()
  }
  out
}

///|
/// One JSON field as a `Json` value, or `null` when the object has no such key. Nested
/// objects (`model_endpoint`, `diagnostics`, `capabilities`) are read through this.
fn json_field(data : Json, key : String) -> Json {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(value) => value
        None => Json::null()
      }
    _ => Json::null()
  }
}

///|
/// The compact `model: <base> (<style>)` line for the endpoint a console launch recorded.
///
/// "" when the API sent no `model_endpoint` (a CLI session, or a launch record written before
/// the console recorded it). The console redacts URL userinfo and never sends a provider key.
fn endpoint_text(data : Json) -> String {
  let endpoint = json_field(data, "model_endpoint")
  match endpoint {
    Object(_) => {
      let base = json_string(endpoint, "api_base")
      let style = json_string(endpoint, "api_style")
      let shown = if base == "" { "gateway default endpoint" } else { base }
      if style == "" {
        "model: " + shown
      } else {
        "model: " + shown + " (" + style + ")"
      }
    }
    _ => ""
  }
}

///|
/// The header of a failure block: the Pod phase when there is one (Kubernetes), else the
/// local container's exited code.
fn failure_header_text(diagnostics : Json) -> String {
  match diagnostics {
    Object(_) => {
      let phase = json_string(diagnostics, "phase")
      let code = json_string(diagnostics, "exit_code")
      if phase != "" {
        "launch failed: Pod phase " + phase
      } else if code != "" {
        "launch failed: exit code " + code
      } else {
        "launch failed"
      }
    }
    _ => ""
  }
}

///|
/// One container diagnostic as a single readable line:
/// `agent: terminated · Error · exit 1 · <kubelet message>`.
fn container_diagnostic_text(row : Json) -> String {
  let name = json_string(row, "name")
  let state = json_string(row, "state")
  let reason = json_string(row, "reason")
  let code = json_string(row, "exit_code")
  let message = json_string(row, "message")
  let shown_name = if name == "" { "container" } else { name }
  let shown_state = if state == "" { "unknown" } else { state }
  let mut line = shown_name + ": " + shown_state
  if reason != "" {
    line = line + " · " + reason
  }
  if code != "" {
    line = line + " · exit " + code
  }
  if message != "" {
    line = line + " · " + message
  }
  line
}

///|
/// One Pod event as a single readable line: `Warning · Failed · <message>`.
fn pod_event_diagnostic_text(row : Json) -> String {
  let event_type = json_string(row, "type")
  let reason = json_string(row, "reason")
  let message = json_string(row, "message")
  let mut label = ""
  if event_type != "" {
    label = event_type
  }
  if reason != "" {
    if label == "" {
      label = reason
    } else {
      label = label + " · " + reason
    }
  }
  if message != "" {
    if label == "" {
      label = message
    } else {
      label = label + " · " + message
    }
  }
  label
}

///|
fn parse_diagnostic_containers(data : Json) -> Array[String] {
  let out : Array[String] = []
  match json_field(data, "containers") {
    Array(items) =>
      for row in items {
        let line = container_diagnostic_text(row)
        if line != "" {
          out.push(line)
        }
      }
    _ => ()
  }
  out
}

///|
fn parse_diagnostic_events(data : Json) -> Array[String] {
  let out : Array[String] = []
  match json_field(data, "events") {
    Array(items) =>
      for row in items {
        let line = pod_event_diagnostic_text(row)
        if line != "" {
          out.push(line)
        }
      }
    _ => ()
  }
  out
}

///|
/// The console's `capabilities` object, or all-enabled when an old console omits it (or sends
/// something that is not an object). When the object is present each flag is read exactly:
/// a missing flag is false, not an old-console default.
fn parse_capabilities(data : Json) -> (Bool, Bool, Bool) {
  let caps = json_field(data, "capabilities")
  match caps {
    Object(_) =>
      (
        json_bool(caps, "send_message"),
        json_bool(caps, "stop_command"),
        json_bool(caps, "stop_session"),
      )
    _ => (true, true, true)
  }
}

///|
fn parse_detail(body : String) -> SessionDetail? {
  let data = parse_json(body)
  match data {
    Object(_) => {
      let diagnostics = json_field(data, "diagnostics")
      let has_diagnostics = match diagnostics {
        Object(_) => true
        _ => false
      }
      let (send_message, stop_command, stop_session) = parse_capabilities(data)
      Some({
        running: json_bool(data, "running"),
        status: json_string(data, "status"),
        turns: json_int(data, "turns"),
        cost_usd: json_double(data, "cost_usd"),
        summary: json_string(data, "summary"),
        harness: json_string(data, "harness"),
        subtasks: parse_subtasks(data),
        backend: json_string(data, "backend"),
        send_message,
        stop_command,
        stop_session,
        endpoint: endpoint_text(data),
        project_id: json_string(data, "project_id"),
        has_diagnostics,
        failure_header: if has_diagnostics {
          failure_header_text(diagnostics)
        } else {
          ""
        },
        failure_containers: if has_diagnostics {
          parse_diagnostic_containers(diagnostics)
        } else {
          []
        },
        failure_events: if has_diagnostics {
          parse_diagnostic_events(diagnostics)
        } else {
          []
        },
      })
    }
    _ => None
  }
}

///|
/// Whether two session-list snapshots describe the same rows. The background refresh uses
/// this to skip a repaint when nothing changed — the sidebar would otherwise be rebuilt every
/// few seconds for no visual difference.
fn same_sessions(left : Array[SessionInfo], right : Array[SessionInfo]) -> Bool {
  if left.length() != right.length() {
    return false
  }
  for i in 0..<left.length() {
    let a = left[i]
    let b = right[i]
    if a.id != b.id ||
      a.status != b.status ||
      a.turns != b.turns ||
      a.cost_usd != b.cost_usd ||
      a.task != b.task {
      return false
    }
  }
  true
}

///|
fn same_strings(left : Array[String], right : Array[String]) -> Bool {
  if left.length() != right.length() {
    return false
  }
  for i in 0..<left.length() {
    if left[i] != right[i] {
      return false
    }
  }
  true
}

///|
fn same_subtasks(left : Array[Subtask], right : Array[Subtask]) -> Bool {
  if left.length() != right.length() {
    return false
  }
  for i in 0..<left.length() {
    let a = left[i]
    let b = right[i]
    if a.kind != b.kind || a.harness != b.harness || a.state != b.state {
      return false
    }
  }
  true
}

///|
/// Whether two session-detail snapshots are the same, so a facts poll that changed nothing
/// does not rebuild the page (and does not disturb focus or the person's reading position).
fn same_detail(left : SessionDetail, right : SessionDetail) -> Bool {
  left.running == right.running &&
  left.status == right.status &&
  left.turns == right.turns &&
  left.cost_usd == right.cost_usd &&
  left.summary == right.summary &&
  left.harness == right.harness &&
  left.backend == right.backend &&
  left.send_message == right.send_message &&
  left.stop_command == right.stop_command &&
  left.stop_session == right.stop_session &&
  left.endpoint == right.endpoint &&
  left.project_id == right.project_id &&
  left.has_diagnostics == right.has_diagnostics &&
  left.failure_header == right.failure_header &&
  same_subtasks(left.subtasks, right.subtasks) &&
  same_strings(left.failure_containers, right.failure_containers) &&
  same_strings(left.failure_events, right.failure_events)
}

///|
fn parse_events(body : String) -> Array[TimelineEvent] {
  let out : Array[TimelineEvent] = []
  match parse_json(body) {
    Array(items) =>
      for row in items {
        out.push({
          seq: json_int(row, "seq"),
          kind: json_string(row, "kind"),
          detail: json_string(row, "detail"),
        })
      }
    _ => ()
  }
  out
}

///|
fn max_seq(events : Array[TimelineEvent]) -> Int32 {
  let mut last = -1
  for event in events {
    if event.seq > last {
      last = event.seq
    }
  }
  last
}

///|
/// Is this page of events *not* a plain continuation of what the timeline already shows?
///
/// The server answers `seq > since` out of a list it renumbers on every request, so a healthy
/// page starts at exactly `last_seq + 1` and ascends one row at a time. Anything else means the
/// list was rebuilt underneath the cursor: a gap (rows renumbered away), a repeat or a step back
/// (rows shown before came back at a new seq, so different rows now sit at the old seqs), or a
/// first row that is not the next one (rows slid in front of the cursor). None of those can be
/// repaired by appending, so the caller reloads the whole timeline.
///
/// An empty answer never reaches here: nothing new is the normal, healthy poll.
fn not_contiguous(fresh : Array[TimelineEvent], last_seq : Int32) -> Bool {
  if fresh.length() == 0 {
    return false
  }
  if fresh[0].seq != last_seq + 1 {
    return true
  }
  for i in 1..<fresh.length() {
    if fresh[i].seq != fresh[i - 1].seq + 1 {
      return true
    }
  }
  false
}

///|
/// Does this page repeat a row the timeline is already showing?
///
/// A rebuild of the server's list renumbers rows, so a row shown at `seq 1` can come back at
/// `seq 2` and `?since=1` hands it over as if it were new. Comparing the row's own words (its
/// kind and detail) against what is on screen catches that, and never fires for genuinely new
/// rows: a new row is one the timeline has not displayed.
fn repeats_shown(
  fresh : Array[TimelineEvent],
  shown : Array[TimelineEvent],
) -> Bool {
  let seen : Array[String] = []
  for event in shown {
    seen.push(event.kind + "\u{0}" + event.detail)
  }
  for event in fresh {
    let key = event.kind + "\u{0}" + event.detail
    if seen.contains(key) {
      return true
    }
  }
  false
}

// ---------------------------------------------------------------------------------------
// Token storage. `sessionStorage` is per-tab and cleared when the tab closes; the token is
// deliberately never in the URL (`?token=` leaks through history, logs and Referer) and
// never in `localStorage` (it would outlive the tab).
// ---------------------------------------------------------------------------------------

///|
fn storage() -> @js.Any {
  @js.globalThis()._get("sessionStorage")
}

///|
fn storage_get(key : String) -> String {
  let raw : @js.Any = storage()._call("getItem", [@js.any(key)])
  let value : String? = @core.identity_option(raw)
  match value {
    Some(v) => v
    None => ""
  }
}

///|
fn storage_set(key : String, value : String) -> Unit {
  storage()._call("setItem", [@js.any(key), @js.any(value)]) |> ignore
}

///|
fn storage_remove(key : String) -> Unit {
  storage()._call("removeItem", [@js.any(key)]) |> ignore
}

///|
fn read_token() -> String {
  storage_get("limesToken")
}

///|
fn save_token(token : String) -> Unit {
  storage_set("limesToken", token)
}

///|
fn clear_token() -> Unit {
  storage_remove("limesToken")
}

///|
fn encode_component(value : String) -> String {
  @js.globalThis()._call("encodeURIComponent", [@js.any(value)]).to_string()
}

// ---------------------------------------------------------------------------------------
// HTTP. One call = one async fetch; the continuations run on the JS microtask queue and set
// signals, which is what makes the screen update.
// ---------------------------------------------------------------------------------------

///|
fn request(
  http_method : String,
  path : String,
  token : String,
  body : String?,
  on_done : (Int32, String) -> Unit,
  on_fail : (String) -> Unit,
) -> Unit {
  @js.run_async(async fn() noraise {
    try {
      let headers : Map[String, String] = { "Authorization": "Bearer " + token }
      let response = match body {
        Some(payload) => {
          headers.set("Content-Type", "application/json")
          @http.fetch(
            path,
            method_=http_method,
            headers~,
            body=@js.any(payload),
          )
        }
        None => @http.fetch(path, method_=http_method, headers~)
      }
      on_done(response.status, response.text())
    } catch {
      error => on_fail(error.to_string())
    }
  })
}

///|
/// The JSON body of `POST /api/sessions/{id}/messages`.
fn message_body(text : String) -> String {
  let entries : Array[(String, Json)] = [("text", Json::string(text))]
  Json::object(Map::Map(entries)).stringify()
}

///|
/// The JSON body of `POST /api/sessions`: the task, plus `model` only when the person gave
/// one (a blank field omits the key, leaving the console's deployment default in charge).
/// `allow_shell` is sent only when true (off by default, so a plain task body stays exactly
/// `{"task":"…"}`).
///
/// The source fields are mutually exclusive (the form keeps one mode): a `project_id` sends the
/// project only; a `repo_url` sends `sources:[{kind:"git",url,ref?}]` (ref omitted when blank);
/// otherwise `sources` names staged upload ids. The id is optional on the wire and the form has
/// no field for it (the console picks the id).
fn new_session_body(
  task : String,
  model~ : String = "",
  allow_shell~ : Bool = false,
  sources~ : Array[String] = [],
  repo_url~ : String = "",
  repo_ref~ : String = "",
  project_id~ : String = "",
) -> String {
  let entries : Array[(String, Json)] = [("task", Json::string(task))]
  if model != "" {
    entries.push(("model", Json::string(model)))
  }
  if allow_shell {
    entries.push(("allow_shell", Json::boolean(true)))
  }
  if project_id != "" {
    // A project session names only the project: the server clones its repository and writes its
    // instructions to /human/project.md. No `sources` key.
    entries.push(("project_id", Json::string(project_id)))
  } else if repo_url != "" {
    let row : Array[(String, Json)] = [
      ("kind", Json::string("git")),
      ("url", Json::string(repo_url)),
    ]
    if repo_ref != "" {
      row.push(("ref", Json::string(repo_ref)))
    }
    entries.push(("sources", Json::array([Json::object(Map::Map(row))])))
  } else if sources.length() > 0 {
    let rows : Array[Json] = []
    for upload_id in sources {
      let row : Array[(String, Json)] = [
        ("kind", Json::string("upload")),
        ("upload_id", Json::string(upload_id)),
      ]
      rows.push(Json::object(Map::Map(row)))
    }
    entries.push(("sources", Json::array(rows)))
  }
  Json::object(Map::Map(entries)).stringify()
}

// ---------------------------------------------------------------------------------------
// App methods
// ---------------------------------------------------------------------------------------

///|
/// Report something the page wants the person to read. `ok` selects the confirming colour
/// instead of the error colour, and is set in the same batch as the text so the two never
/// disagree across a repaint.
fn App::say(self : App, text : String, ok~ : Bool = false) -> Unit {
  @resource.batch(fn() {
    self.notice_ok.set(ok)
    self.notice.set(text)
  })
}

///|
/// Clear the notice (and its colour) without saying anything.
fn App::clear_notice(self : App) -> Unit {
  self.say("")
}

///|
/// Raise or clear the non-blocking connection-health banner. Separate from `notice` so a
/// failed background poll never overwrites what an action just reported.
fn App::set_connection(self : App, down : Bool) -> Unit {
  let next = if down { "console unreachable — retrying" } else { "" }
  if self.connection.get() != next {
    self.connection.set(next)
  }
}

///|
/// The token form's Connect button.
fn App::connect(self : App) -> Unit {
  let token = self.token_draft.val.trim().to_owned()
  if token == "" {
    self.notice.set("Paste the console token first.")
    return
  }
  save_token(token)
  self.token.set(token)
  self.token_draft.val = token
  self.clear_notice()
  self.phase.set("loading")
  self.load_sessions()
}

///|
/// Forget the token and go back to the form.
fn App::disconnect(self : App) -> Unit {
  self.focus_after.val = "token-input"
  clear_token()
  self.stop_polling()
  self.stop_list_polling()
  self.reset_delete()
  self.token.set("")
  self.phase.set("need-token")
  self.sessions.set([])
  self.selected.set("")
  self.events.set([])
  self.detail.set("idle")
  self.meta.set(None)
  self.show_tools.set(false)
  self.tools.set([])
  self.tools_loaded.set(false)
  self.tools_loading.set(false)
  self.tools_error.set("")
  self.tools_unsupported.set(false)
  self.close_files()
  self.clear_files_data()
  self.reset_human_state()
  self.reset_projects_state()
  self.reset_proposals_state()
  self.reset_registries_state()
  self.host_files.set(false)
  self.host_loaded.set(false)
  self.host_bridge.set(None)
  self.host_bridge_note.set("")
  self.reset_folder_snapshot()
  self.reset_save_folder()
  self.set_connection(false)
  self.clear_notice()
}

///|
/// A 401: the token is wrong or expired. Drop it and ask again instead of retrying.
fn App::reject_token(self : App) -> Unit {
  self.focus_after.val = "token-input"
  clear_token()
  self.stop_polling()
  self.stop_list_polling()
  self.reset_delete()
  self.token.set("")
  self.phase.set("need-token")
  self.sessions.set([])
  self.selected.set("")
  self.events.set([])
  self.detail.set("idle")
  self.meta.set(None)
  self.show_tools.set(false)
  self.tools.set([])
  self.tools_loaded.set(false)
  self.tools_loading.set(false)
  self.tools_error.set("")
  self.tools_unsupported.set(false)
  self.close_files()
  self.clear_files_data()
  self.reset_human_state()
  self.reset_projects_state()
  self.reset_proposals_state()
  self.reset_registries_state()
  self.host_files.set(false)
  self.host_loaded.set(false)
  self.host_bridge.set(None)
  self.host_bridge_note.set("")
  self.reset_folder_snapshot()
  self.reset_save_folder()
  self.set_connection(false)
  self.notice.set("invalid or expired token — connect again")
}

///|
/// `GET /api/sessions`; also the loading and retry entry point.
fn App::load_sessions(self : App) -> Unit {
  let token = self.token.get()
  if token == "" {
    return
  }
  self.stop_list_polling()
  self.phase.set("loading")
  self.set_connection(false)
  self.clear_notice()
  // File sources are gated by `GET /api/host`; fetching it with the list means a reconnect or
  // Retry re-reads the capability too, and nothing file-related is called before it answers.
  self.load_host()
  self.load_projects()
  request(
    "GET",
    "/api/sessions",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status != 200 {
        self.phase.set("error")
        self.notice.set(
          "could not load sessions (HTTP " +
          status.to_string() +
          "): " +
          api_error(body),
        )
        return
      }
      let sessions = parse_sessions(body)
      self.sessions.set(sessions)
      self.phase.set("ready")
      self.clear_notice()
      self.start_list_polling()
    },
    fn(message) {
      self.stop_list_polling()
      self.phase.set("error")
      self.notice.set("could not reach the console: " + message)
    },
  )
}

///|
/// Background refresh of the session list: no loading view, no notice, and a result that did
/// not change anything does not repaint the page. A 401 still sends the person back to the
/// token form; any other failure raises the non-blocking connection banner and is retried on
/// the next tick. A successful refresh that no longer lists the selected session clears the
/// selection and polling and says so, instead of leaving a ghost detail on screen.
fn App::poll_sessions(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.phase.get() != "ready" || self.list_polling.val {
    return
  }
  self.list_polling.val = true
  request(
    "GET",
    "/api/sessions",
    token,
    None,
    fn(status, body) {
      self.list_polling.val = false
      if status == 401 {
        self.reject_token()
        return
      }
      if self.phase.get() != "ready" {
        return
      }
      if status != 200 {
        self.set_connection(true)
        return
      }
      self.set_connection(false)
      let fresh = parse_sessions(body)
      if !same_sessions(self.sessions.get(), fresh) {
        self.sessions.set(fresh)
      }
      let selected = self.selected.get()
      if selected != "" && !session_listed(fresh, selected) {
        self.clear_selection()
        self.say("session " + selected + " is no longer available")
      }
    },
    fn(_message) {
      self.list_polling.val = false
      if self.phase.get() == "ready" {
        self.set_connection(true)
      }
    },
  )
}

///|
/// Whether a session list still carries `id`.
fn session_listed(rows : Array[SessionInfo], id : String) -> Bool {
  for row in rows {
    if row.id == id {
      return true
    }
  }
  false
}

///|
/// Stop polling and clear the selected session's detail/timeline (used when the console no
/// longer lists it). The list itself keeps refreshing; the caller reports why.
fn App::clear_selection(self : App) -> Unit {
  self.stop_polling()
  self.reset_delete()
  // The Files view belongs to the session that just vanished; close it with the selection,
  // and drop any composer attachments staged for it.
  self.close_files()
  self.clear_files_data()
  self.reset_human_state()
  self.selected.set("")
  self.events.set([])
  self.detail.set("idle")
  self.meta.set(None)
  self.last_seq.val = -1
  self.polling.val = false
}

///|
fn App::start_list_polling(self : App) -> Unit {
  self.stop_list_polling()
  let timer = @js.setInterval(fn() { self.poll_sessions() }, list_poll_ms)
  self.list_poll.val = Some(timer)
}

///|
fn App::stop_list_polling(self : App) -> Unit {
  match self.list_poll.val {
    Some(timer) => {
      @js.clearInterval(timer)
      self.list_poll.val = None
    }
    None => ()
  }
  self.list_polling.val = false
}

///|
/// Pick a session: reset its timeline, load it from the beginning, then poll for more.
fn App::select(self : App, id : String) -> Unit {
  self.stop_polling()
  // A pending "Confirm delete?" belongs to the session that was selected before.
  self.reset_delete()
  // Picking a session leaves the Tool artifacts panel / Projects view for that session's
  // detail; the tools state (and any in-flight load) is kept, so reopening the panel does not
  // refetch.
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  // The Files view belongs to the previous session: close it and forget its data, so a late
  // answer for the old id cannot appear under the new selection.
  self.close_files()
  self.clear_files_data()
  // Human-channel files belong to the previous session too: clear the composer's staged items
  // and its list, then load the new session's list (a late answer for the old id is ignored).
  self.reset_human_state()
  self.selected.set(id)
  self.events.set([])
  self.detail.set("loading")
  self.meta.set(None)
  self.clear_notice()
  self.last_seq.val = -1
  self.load_facts()
  self.load_human_files(id)
  self.load_events()
  self.start_polling()
}

///|
/// `GET /api/sessions/{id}` — liveness, counters and the closing summary. Its failure is
/// not fatal: the timeline and the data the list carried stay on screen, and a background
/// failure raises the connection banner. A 404 means the selected session disappeared: clear
/// the selection and polling instead of leaving a ghost detail.
fn App::load_facts(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" {
    return
  }
  request(
    "GET",
    "/api/sessions/" + encode_component(id),
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if self.selected.get() != id {
        return
      }
      if status == 404 {
        self.set_connection(false)
        self.clear_selection()
        self.say("session " + id + " is no longer available")
        return
      }
      if status != 200 {
        self.set_connection(true)
        return
      }
      self.set_connection(false)
      match parse_detail(body) {
        Some(fresh) => {
          let unchanged = match self.meta.get() {
            Some(old) => same_detail(old, fresh)
            None => false
          }
          if !unchanged {
            self.meta.set(Some(fresh))
          }
        }
        None => ()
      }
    },
    fn(_message) { if self.selected.get() == id { self.set_connection(true) } },
  )
}

///|
/// One background refresh of the selected session's facts. A finished/failed session's
/// facts are settled, so only a running or still-unknown session is polled; the list's own
/// timer keeps showing a newly started or ended session in the sidebar.
fn App::poll_facts(self : App) -> Unit {
  let active = match self.meta.get() {
    Some(meta) => meta.running
    None => true
  }
  if active && self.selected.get() != "" {
    self.load_facts()
  }
}

///|
/// `GET /api/sessions/{id}/events` — everything the timeline has not shown yet.
fn App::load_events(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" {
    return
  }
  self.detail.set("loading")
  request(
    "GET",
    "/api/sessions/" + encode_component(id) + "/events",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      // A slower response for a session the person has already left is not shown.
      if self.selected.get() != id {
        return
      }
      if status == 404 {
        self.set_connection(false)
        self.clear_selection()
        self.say("session " + id + " is no longer available")
        return
      }
      if status != 200 {
        self.detail.set("error")
        self.notice.set(
          "could not load events (HTTP " +
          status.to_string() +
          "): " +
          api_error(body),
        )
        return
      }
      self.set_connection(false)
      let fresh = parse_events(body)
      self.last_seq.val = max_seq(fresh)
      self.detail.set("ready")
      self.events.set(fresh)
    },
    fn(message) {
      if self.selected.get() != id {
        return
      }
      self.detail.set("error")
      self.notice.set("could not load events: " + message)
    },
  )
}

///|
/// One poll: only events with a `seq` greater than the last one already shown.
///
/// `seq` is the server's index in a list it rebuilds on every request, not a stable id
/// (`crates/session/src/timeline.rs`): the transcript comes first, then `exec.jsonl` sorted by
/// timestamp, then the task ledger. A background task starting or a sub-agent's exec recorded
/// late *inserts* rows in the middle, so every later `seq` moves up and the rows that slid down
/// to `seq <= since` are never returned again — the timeline would silently lose them.
///
/// The client cannot see the list, only the page it asked for, so it checks what that page makes
/// impossible: it must continue right after the last `seq` already shown, and it must not
/// repeat a row the timeline is already displaying (a renamed `seq` brings an old row back under
/// a new number, which is exactly how a renumber shows up). Either way the cursor no longer
/// describes the list, so the whole timeline is re-read from the start. Stable ids on the server
/// are the real fix and are an upstream issue; this is the mitigation available in the client.
fn App::poll_events(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  // Only poll once the initial timeline loaded: until then there is no `seq` to page from,
  // and after a failed load the Retry button in the timeline is the way back in.
  if token == "" || id == "" || self.polling.val || self.detail.get() != "ready" {
    return
  }
  self.polling.val = true
  request(
    "GET",
    "/api/sessions/" +
    encode_component(id) +
    "/events?since=" +
    self.last_seq.val.to_string(),
    token,
    None,
    fn(status, body) {
      self.polling.val = false
      if status == 401 {
        self.reject_token()
        return
      }
      if self.selected.get() != id {
        return
      }
      if status == 404 {
        self.set_connection(false)
        self.clear_selection()
        self.say("session " + id + " is no longer available")
        return
      }
      if status != 200 {
        self.set_connection(true)
        return
      }
      self.set_connection(false)
      let fresh = parse_events(body)
      if fresh.length() == 0 {
        return
      }
      if not_contiguous(fresh, self.last_seq.val) ||
        repeats_shown(fresh, self.events.get()) {
        // Drop the cursor and re-read: `load_events` replaces the timeline wholesale.
        self.last_seq.val = -1
        self.events.set([])
        self.load_events()
        return
      }
      let merged : Array[TimelineEvent] = []
      for event in self.events.get() {
        merged.push(event)
      }
      for event in fresh {
        merged.push(event)
      }
      let last = max_seq(fresh)
      if last > self.last_seq.val {
        self.last_seq.val = last
      }
      self.events.set(merged)
    },
    fn(_message) {
      // A failed poll is retried on the next tick; the banner says the console is unreachable
      // while keeping the timeline on screen.
      self.polling.val = false
      if self.selected.get() == id {
        self.set_connection(true)
      }
    },
  )
}

///|
fn App::start_polling(self : App) -> Unit {
  self.stop_polling()
  let timer = @js.setInterval(fn() { self.poll_events() }, poll_ms)
  self.poll.val = Some(timer)
  let facts_timer = @js.setInterval(fn() { self.poll_facts() }, facts_poll_ms)
  self.facts_poll.val = Some(facts_timer)
}

///|
fn App::stop_polling(self : App) -> Unit {
  match self.poll.val {
    Some(timer) => {
      @js.clearInterval(timer)
      self.poll.val = None
    }
    None => ()
  }
  match self.facts_poll.val {
    Some(timer) => {
      @js.clearInterval(timer)
      self.facts_poll.val = None
    }
    None => ()
  }
}

///|
/// `POST /api/sessions/{id}/messages` — one line to the agent's inbox.
fn App::send(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" {
    return
  }
  let meta = match self.meta.get() {
    Some(meta) => meta
    None => return
  }
  if !meta.send_message {
    return
  }
  let text = self.draft.val.trim().to_owned()
  if text == "" {
    self.notice.set("Nothing to send.")
    return
  }
  self.draft.val = ""
  request(
    "POST",
    "/api/sessions/" + encode_component(id) + "/messages",
    token,
    Some(message_body(text)),
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 || status == 201 {
        self.draft.val = ""
        // \`draft\` is a \`Ref\`, so clearing it does not repaint: the box is a live DOM input and
        // would keep showing the line that was just sent. Clear the element itself, and only if
        // it still holds what was sent — a line typed while the request was in flight is the
        // person's, not ours to throw away.
        clear_say_box(text)
        let continued = json_bool(parse_json(body), "continued")
        if continued {
          self.say("message sent; continuing the session", ok=true)
          self.load_facts()
          self.load_events()
          self.start_polling()
          // The new host can still be taking the session lock when this response arrives.
          // One delayed refresh makes the newly running session visible to the poll again.
          let _ = @js.setTimeout(
            fn() { if self.selected.get() == id { self.load_facts() } },
            1200,
          )
        } else {
          // The console writes \`human/inbox.jsonl\`; the agent reads it on its next turn, so the
          // notice says queued rather than delivered. A finished session still has an inbox,
          // but the person should know nothing is running to pick it up yet.
          let suffix = match self.meta.get() {
            Some(current) =>
              if current.running {
                ""
              } else {
                " (session is not running)"
              }
            None => ""
          }
          self.say("queued for the agent's next turn" + suffix, ok=true)
        }
      } else {
        self.draft.val = text
        set_say_box(text)
        self.notice.set(
          "could not send (HTTP " + status.to_string() + "): " + api_error(body),
        )
      }
    },
    fn(message) {
      self.draft.val = text
      set_say_box(text)
      self.notice.set("could not send: " + message)
    },
  )
}

///|
/// Put `text` into the message box on screen. Used to give a failed line back: like clearing,
/// this is a DOM write because the draft is a `Ref` and no repaint is coming.
fn set_say_box(text : String) -> Unit {
  match @doc.document().getElementById("say-input") {
    Some(element) => element.as_any()._set("value", @js.any(text))
    None => ()
  }
}

///|
/// Empty the message box on screen after a successful send, unless the person has already typed
/// something newer into it.
fn clear_say_box(sent : String) -> Unit {
  match @doc.document().getElementById("say-input") {
    Some(element) => {
      let shown = element.as_any()._get("value").to_string()
      if shown == sent {
        element.as_any()._set("value", @js.any(""))
      }
    }
    None => ()
  }
}

///|
/// `POST /api/sessions/{id}/stop` — ask the host to stop the running command.
fn App::stop_session(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" {
    return
  }
  let meta = match self.meta.get() {
    Some(meta) => meta
    None => return
  }
  if !meta.stop_command || !meta.running {
    return
  }
  request(
    "POST",
    "/api/sessions/" + encode_component(id) + "/stop",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.say("stop requested", ok=true)
      } else {
        self.notice.set(
          "could not request a stop (HTTP " +
          status.to_string() +
          "): " +
          api_error(body),
        )
      }
    },
    fn(message) { self.notice.set("could not request a stop: " + message) },
  )
}

// --- new session -------------------------------------------------------------------------
//
// The New button swaps itself for an inline form (one task textarea + Create/Cancel). The
// form is a signal-driven shape change rendered by the same root effect, not a dialog: a
// browser modal (`window.confirm`, `alert`) would block the page and cannot be driven from a
// test, and the server's refusals have sentences worth showing in place.

///|
/// Show the inline task form. A fresh form starts with no attached files and "Run commands" off.
fn App::open_new(self : App) -> Unit {
  self.focus_after.val = "new-task"
  self.new_task.val = ""
  self.new_model.val = ""
  self.new_repo_url.val = ""
  self.new_repo_ref.val = ""
  self.new_repo_selected.set(false)
  self.new_project.set("")
  self.staged.set([])
  self.upload_progress.set("")
  self.new_allow_shell.set(false)
  self.creating.set(false)
  self.reset_folder_snapshot()
  self.new_open.set(true)
  // The Project select is filled from the projects loaded on connect and refreshed by the
  // Projects view (open, Refresh, create/delete); opening the form itself makes no request, so
  // an expired token only surfaces on an actual action.
  self.clear_notice()
}

///|
/// Close the form without starting anything. Any staging this form reserved is dropped
/// best-effort (the server also sweeps it by TTL).
fn App::cancel_new(self : App) -> Unit {
  if self.creating.get() || self.folder_uploading.get() {
    return
  }
  for item in self.staged.get() {
    if item.upload_id != "" {
      self.delete_upload(item.upload_id)
    }
  }
  self.focus_after.val = "new-session"
  self.clear_new_form()
  self.clear_notice()
}

///|
/// `POST /api/sessions` — start one session from the inline form.
///
/// With attached files, the selected files are uploaded first (`POST /api/uploads`, then `PUT
/// /api/uploads/{id}/content`); files already uploaded in a failed attempt are reused, and a
/// failure keeps the form, the task and the staged ids for a retry. The statuses the console
/// documents are handled by their meaning: `201` closes the form and selects the new session,
/// `501` says the deployment is read-only in the console's own words, and `400`/`403`/`409`
/// show the `error` sentence verbatim. `creating` guards against a double submit.
fn App::create_new(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.creating.get() {
    return
  }
  if self.folder_busy.get() {
    self.notice.set("Wait for the folder picker/snapshot to finish.")
    return
  }
  let task = self.new_task.val.trim().to_owned()
  if task == "" {
    self.notice.set("Describe the task first.")
    return
  }
  let staged = self.staged.get()
  let repo_url = self.new_repo_url.val.trim().to_owned()
  let repo_selected = repo_source_selected(repo_url)
  let project_selected = self.new_project.get() != ""
  let files_selected = staged.length() > 0
  if source_mode_count(files_selected, repo_selected, project_selected) > 1 {
    self.notice.set(mixed_sources_error())
    return
  }
  let mode = source_mode(files_selected, repo_selected, project_selected)
  let has_source = source_selected(
    files_selected, repo_selected, project_selected,
  )
  if source_needs_shell_grant(has_source, self.effective_allow_shell()) {
    self.notice.set(source_shell_consent_error(mode))
    return
  }
  let mut needs_upload = false
  for item in staged {
    if !(item.state == "uploaded" && item.upload_id != "") {
      needs_upload = true
    }
  }
  self.creating.set(true)
  self.clear_notice()
  if needs_upload {
    self.upload_next(0)
  } else {
    self.submit_create()
  }
}

///|
/// Refresh the list after a `201`, then select the new session: its timeline starts from an
/// empty `since` (the list refresh deliberately does not blank the page with the loading
/// view — the current list is still usable).
fn App::after_create(self : App, id : String) -> Unit {
  let token = self.token.get()
  request(
    "GET",
    "/api/sessions",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        self.sessions.set(parse_sessions(body))
      }
      self.phase.set("ready")
      self.select(id)
      // `select` clears the notice; the start confirmation is the one thing this path has to
      // say, so it goes last.
      self.say("started " + id, ok=true)
    },
    fn(_message) {
      // The POST already succeeded; the list refresh failing must not erase that fact.
      self.phase.set("ready")
      self.select(id)
      self.say("started " + id, ok=true)
    },
  )
}

// --- delete session ----------------------------------------------------------------------

///|
/// Drop the delete confirmation and cancel its timer, if one is pending.
fn App::reset_delete(self : App) -> Unit {
  self.confirm_delete.set(false)
  match self.delete_timer.val {
    Some(timer) => {
      @js.clearTimeout(timer)
      self.delete_timer.val = None
    }
    None => ()
  }
}

///|
/// The Delete button. The first click only asks ("Confirm delete?"); a second click within
/// 3 s sends the DELETE, and the timer puts the button back to "Delete" otherwise. This is a
/// repaint instead of `window.confirm`, which jsdom cannot test and which blocks the page.
fn App::request_delete(self : App) -> Unit {
  if self.selected.get() == "" || self.deleting.get() {
    return
  }
  match self.meta.get() {
    Some(meta) => if !meta.stop_session { return }
    None => return
  }
  if self.confirm_delete.get() {
    self.delete_selected()
    return
  }
  self.reset_delete()
  self.confirm_delete.set(true)
  let timer = @js.setTimeout(
    fn() {
      self.confirm_delete.set(false)
      self.delete_timer.val = None
    },
    3000,
  )
  self.delete_timer.val = Some(timer)
}

///|
/// `DELETE /api/sessions/{id}` — stop and remove the selected session.
///
/// On `200` the row is not removed locally: the list and the selected detail are refreshed
/// silently from the API, so a session the console still records (for example a Pod that
/// merely reported `stopped`) stays selected with its derived status. Only when the refreshed
/// list no longer carries the id is the selection and its polling cleared. On
/// `404`/`409`/`501`/`403` the console's `error` sentence is shown and the list is untouched.
fn App::delete_selected(self : App) -> Unit {
  let token = self.token.get()
  let id = self.selected.get()
  if token == "" || id == "" || self.deleting.get() {
    return
  }
  match self.meta.get() {
    Some(meta) => if !meta.stop_session { return }
    None => return
  }
  self.reset_delete()
  self.deleting.set(true)
  request(
    "DELETE",
    "/api/sessions/" + encode_component(id),
    token,
    None,
    fn(status, body) {
      self.deleting.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status != 200 {
        self.notice.set(
          "could not stop the session (HTTP " +
          status.to_string() +
          "): " +
          api_error(body),
        )
        return
      }
      self.say("stopped " + id, ok=true)
      self.refresh_after_stop(id)
    },
    fn(message) {
      self.deleting.set(false)
      self.notice.set("could not stop the session: " + message)
    },
  )
}

///|
/// Silently re-read the list (and, when the stopped session is still selected, its detail)
/// after a successful DELETE. No loading view and no cleared notice: the "stopped <id>"
/// confirmation stays up. If the API still lists the session it stays selected and its
/// derived status (e.g. `stopped`) is shown; if it is gone, selection and polling are cleared.
fn App::refresh_after_stop(self : App, id : String) -> Unit {
  let token = self.token.get()
  if token == "" {
    return
  }
  request(
    "GET",
    "/api/sessions",
    token,
    None,
    fn(status, body) {
      if status == 401 {
        self.reject_token()
        return
      }
      if status != 200 {
        return
      }
      self.set_connection(false)
      let fresh = parse_sessions(body)
      if !same_sessions(self.sessions.get(), fresh) {
        self.sessions.set(fresh)
      }
      let current = self.selected.get()
      if current == "" {
        return
      }
      if !session_listed(fresh, current) {
        self.clear_selection()
        if current == id {
          self.say("stopped " + id, ok=true)
        } else {
          self.say("session " + current + " is no longer available")
        }
      } else if current == id {
        self.load_facts()
      }
    },
    fn(_message) { () },
  )
}

// --- tool artifacts -----------------------------------------------------------------------
//
// The read-only Tool artifacts panel is fetched lazily on first open, so a page that never opens
// it makes no `/api/tools` request. The panel renders the console's registry metadata and offers
// no write action; a 404 from an older console is "unsupported", not an error.

///|
/// The sidebar's Tool artifacts button: close the panel when it is open, otherwise open it and
/// fetch the registry if this page has not loaded it yet. An already-loaded panel never
/// refetches on reopen; Refresh is the explicit refetch.
fn App::toggle_tools(self : App) -> Unit {
  if self.show_tools.get() {
    self.show_tools.set(false)
    return
  }
  // Tools, Files, Projects and Proposals share the right pane; opening one closes the others.
  self.close_files()
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_tools.set(true)
  if !self.tools_loaded.get() {
    self.load_tools()
  }
}

///|
/// `GET /api/tools`: the tool registry's metadata. `404` means an older console without the
/// endpoint, which the panel reports as unsupported rather than as an error; any other non-200
/// is shown as a failure and leaves `tools_loaded` where it was, so closing and reopening (or
/// Refresh) tries again. `tools_loading` is true only while the request is in flight, which is
/// what disables Refresh.
fn App::load_tools(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.tools_loading.get() {
    return
  }
  self.tools_loading.set(true)
  self.tools_error.set("")
  request(
    "GET",
    "/api/tools",
    token,
    None,
    fn(status, body) {
      self.tools_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if self.token.get() != token {
        // The page was disconnected or its token replaced while the request was in flight: an
        // answer to the old session must not resurrect the panel's state.
        return
      }
      if status == 404 {
        self.tools.set([])
        self.tools_loaded.set(true)
        self.tools_unsupported.set(true)
        self.tools_error.set("")
        return
      }
      if status == 200 {
        self.tools.set(parse_tools(body))
        self.tools_loaded.set(true)
        self.tools_unsupported.set(false)
        self.tools_error.set("")
        return
      }
      self.tools_error.set(
        "could not load tool artifacts (HTTP " +
        status.to_string() +
        "): " +
        api_error(body),
      )
    },
    fn(message) {
      self.tools_loading.set(false)
      if self.token.get() != token {
        return
      }
      self.tools_error.set("could not reach the console: " + message)
    },
  )
}

///|
/// The Refresh button: always refetch, clearing a previous error or 404's unsupported state so
/// the panel can show loading and then the new answer.
fn App::refresh_tools(self : App) -> Unit {
  if self.token.get() == "" || self.tools_loading.get() {
    return
  }
  self.tools_error.set("")
  self.tools_unsupported.set(false)
  self.load_tools()
}

///|
/// Repaint the whole page from the current signals.
///
/// One root effect renders the whole screen: the panes are small, and shape-changing
/// regions (the session list, the timeline) then need no separate container plumbing.
/// Focus and the draft text survive the repaint because the input's value comes from
/// `draft` and the focused element is re-focused by id afterwards.
///
/// The repaint replaces the subtree, so every scroll position starts at the top again. The
/// timeline is only carried back to the newest event when it *was* at the newest event (or
/// the person just picked a session): a person reading older turns keeps their place while
/// the 1.5 s poll appends rows below.
fn App::render(self : App) -> Unit {
  let doc = @doc.document()
  let focus_id = doc.activeElement().id()
  let token = self.token.get()
  let phase = self.phase.get()
  // The detail pane (`#detail-body`) is the scroll container, not the `<ul id="timeline">`
  // inside it: `.pane` owns the overflow. Read the pane's position before `render_to`, which
  // replaces the whole subtree.
  let detail_pane = doc.getElementById("detail-body")
  let list_pane = doc.getElementById("session-list")
  // The Tool artifacts view is its own scroll container (`#tools-view`), and a refresh repaint
  // replaces it too: read its position here and put it back below, clamped by the browser when
  // the list changed. A switch into the view starts at the top (there was no pane before).
  let tools_pane = doc.getElementById("tools-view")
  let files_pane = doc.getElementById("files-view")
  let selected = self.selected.get()
  let selection_changed = self.shown_selected.val != selected
  let follow_tail = !selection_changed && should_follow_tail(detail_pane)
  let detail_scroll = match detail_pane {
    Some(element) => element.scrollTop()
    None => 0
  }
  let list_scroll = match list_pane {
    Some(element) => element.scrollTop()
    None => 0
  }
  let tools_scroll = match tools_pane {
    Some(element) => element.scrollTop()
    None => 0
  }
  let files_scroll = match files_pane {
    Some(element) => element.scrollTop()
    None => 0
  }
  let node = if token == "" || phase == "need-token" {
    auth_view(self)
  } else if phase == "loading" {
    loading_view()
  } else if phase == "error" {
    error_view(self)
  } else {
    main_view(self)
  }
  render_to(self.el, node)
  // A control that is replaced by a different control (opening the New form, returning to
  // the token form) names the element that should receive focus after the repaint.
  let focus_after = self.focus_after.val
  if focus_after != "" {
    match doc.getElementById(focus_after) {
      Some(element) => element.as_any()._call("focus", []) |> ignore
      None => ()
    }
    self.focus_after.val = ""
  } else if focus_id != "" {
    match doc.getElementById(focus_id) {
      Some(element) => element.as_any()._call("focus", []) |> ignore
      None => ()
    }
  }
  self.shown_selected.val = selected
  // Keep the sidebar where the person left it even when the list refreshes.
  match doc.getElementById("session-list") {
    Some(element) => element.setScrollTop(list_scroll)
    None => ()
  }
  // A switch to another session starts at its top (title, task, status); otherwise follow
  // the newest event only if the pane was already at its end, and hold the reading position
  // when it was not. The 1.5 s timeline repaint must not yank a person who scrolled up.
  match doc.getElementById("detail-body") {
    Some(element) =>
      if selection_changed {
        element.setScrollTop(0)
      } else if follow_tail {
        element.setScrollTop(element.scrollHeight())
      } else {
        element.setScrollTop(detail_scroll)
      }
    None => ()
  }
  // Keep the Tool artifacts panel where the person left it when Refresh (or any other repaint)
  // rebuilds it; a brand-new view had no pane and therefore starts at the top.
  match doc.getElementById("tools-view") {
    Some(element) => element.setScrollTop(tools_scroll)
    None => ()
  }
  // Same for the Files view: a background poll or a preview repaint must not throw the person
  // back to the top of a long workspace listing.
  match doc.getElementById("files-view") {
    Some(element) => element.setScrollTop(files_scroll)
    None => ()
  }
}

///|
/// Should the repaint carry the detail pane to its newest event?
///
/// True only when the pane already had something to scroll and was at its end, so following
/// the timeline is what the person expects. A pane shorter than its viewport is not "at the
/// end": when the first events arrive it stays at the top instead of jumping past the title.
/// No pane (first render, or a different screen) is not at the end either.
fn should_follow_tail(pane : @doc.Element?) -> Bool {
  match pane {
    Some(element) => {
      let scrollable = element.scrollHeight() > element.clientHeight()
      let short_of_end = element.scrollHeight() -
        element.clientHeight() -
        element.scrollTop()
      scrollable && short_of_end <= scroll_slack
    }
    None => false
  }
}

// ---------------------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------------------

///|
/// The one live notice line. It is rendered in the New form while that form is open (so a
/// refusal for a task is beside the task) and above the detail pane otherwise.
fn notice_node(app : App) -> DomNode {
  p(
    id="notice",
    class=notice_class(app.notice_ok.get()),
    dyn_attrs=[
      ("aria-live", attr_static("polite")),
      ("aria-atomic", attr_static("true")),
    ],
  ) <| [
    text(app.notice.get()),
  ]
}

///|
fn kind_class(kind : String) -> String {
  if kind == "system" ||
    kind == "model" ||
    kind == "tool" ||
    kind == "human" ||
    kind == "status" ||
    kind == "task" ||
    kind == "done" {
    kind
  } else {
    "unknown"
  }
}

///|
fn compact_cost(cost : Double) -> String {
  if cost == 0.0 {
    ""
  } else {
    "$" + money(cost)
  }
}

///|
/// A dollar amount to the cent, e.g. `0.30000000000000004` → `"0.30"`.
///
/// Spend comes off the wire as a JSON double, so it carries binary noise (`0.1 + 0.2` is
/// `0.30000000000000004`) and `Double::to_string` would print all of it. Money is shown to the
/// cent: round half-up to an integer number of cents, then place the decimal point by hand so
/// no floating-point formatting can reintroduce a tail.
fn money(amount : Double) -> String {
  let cents = (amount * 100.0 + 0.5).to_int()
  let sign = if cents < 0 { "-" } else { "" }
  let magnitude = if cents < 0 { -cents } else { cents }
  let whole = magnitude / 100
  let fraction = magnitude % 100
  let padded = if fraction < 10 {
    "0" + fraction.to_string()
  } else {
    fraction.to_string()
  }
  sign + whole.to_string() + "." + padded
}

///|
fn session_rows(app : App) -> Array[DomNode] {
  let sessions = app.sessions.get()
  let selected = app.selected.get()
  let rows : Array[DomNode] = []
  if sessions.length() == 0 {
    rows.push(
      li(class=empty_class()) <| [
        text("No sessions yet — start one with New session."),
      ],
    )
  }
  for session in sessions {
    let is_selected = session.id == selected
    let id = session.id
    // The id is what a person quotes in a report, but it is not what they read: the task is
    // the row's title, the id stays beside it in the meta line for a bug report.
    let task = session.task
    let title = if task == "" { id } else { id + " — " + task }
    let status = session.status
    rows.push(
      li(
        // The row keeps an id so a repaint can restore keyboard focus to it.
        id="session-" + id,
        class=session_row_class(is_selected),
        // A row is the page's primary navigation, so it is reachable and operable without a
        // mouse: focusable with `tabindex`, announced as a control, selected on Enter or Space.
        dyn_attrs=[
          ("tabindex", attr_static("0")),
          ("role", attr_static("button")),
          ("title", attr_static(title)),
          (
            "aria-current",
            attr_static(if is_selected { "true" } else { "false" }),
          ),
        ],
        on=events()
          .click(fn(_) { app.select(id) })
          .keydown(fn(ev) {
            let key = ev.key
            if key == "Enter" || key == " " {
              // Space would otherwise scroll the page.
              ev.preventDefault()
              app.select(id)
            }
          }),
      ) <| [
        div(class=session_title_class()) <| [
          span(class=session_task_class()) <| [
            text(if task == "" { "(untitled session)" } else { task }),
          ],
        ],
        div(class=session_meta_class()) <| [
          span(class=session_id_class()) <| [
            text(id),
          ],
          span(class=session_status_class(status)) <| [
            text(status),
          ],
          span(class=session_turns_class()) <| [
            text(session.turns.to_string() + " turns"),
          ],
          span(class=session_cost_class()) <| [
            text(compact_cost(session.cost_usd)),
          ],
        ],
      ],
    )
  }
  rows
}

///|
/// Why the Send action is unavailable for a loaded session, or "" when it is available.
fn send_unavailable(meta : SessionDetail) -> String {
  if meta.send_message {
    ""
  } else if meta.backend == "k8s" {
    "No shared human channel for this Kubernetes session; configure " +
    "LIMES_LAUNCHER_HUMAN_PVC to send messages."
  } else {
    "Sending messages is unavailable for this session."
  }
}

///|
/// Why Stop command is unavailable for a loaded session, or "" when it is available.
fn stop_command_unavailable(meta : SessionDetail) -> String {
  if meta.backend == "k8s" {
    "Soft stop is unavailable for Kubernetes Pods; use Stop session to remove the Pod."
  } else if !meta.running {
    "Session is not running."
  } else if !meta.stop_command {
    "Stopping the running command is unavailable for this session."
  } else {
    ""
  }
}

///|
/// Why Stop session is unavailable for a loaded session, or "" when it is available.
fn stop_session_unavailable(meta : SessionDetail) -> String {
  if meta.stop_session {
    ""
  } else if meta.backend == "" {
    "This session was not started by this console."
  } else {
    "Stopping this session is unavailable from this console."
  }
}

///|
/// Join the visible action hints into one small paragraph.
fn join_hints(hints : Array[String]) -> String {
  let mut text = ""
  for hint in hints {
    if hint != "" {
      if text != "" {
        text = text + " "
      }
      text = text + hint
    }
  }
  text
}

///|
/// The top of the session list: the New button, or the inline form it opens.
fn new_session_zone(app : App) -> DomNode {
  if app.new_open.get() {
    let creating = app.creating.get()
    let create_label = if creating {
      if app.upload_progress.get() != "" {
        "Uploading…"
      } else {
        "Creating…"
      }
    } else {
      "Create"
    }
    // Any source (files, repository or project) without a ticked Run commands cannot be
    // submitted: selecting a source never grants shell. The button is disabled with the reason
    // in its title, and `create_new` re-checks the same conditions for Ctrl/⌘+Enter and reports
    // the form error. `mixed` is a defensive state the controls keep from happening.
    let staged_count = app.staged.get().length()
    let repo_selected = app.new_repo_selected.get()
    let project_selected = app.new_project.get() != ""
    let mode = source_mode(staged_count > 0, repo_selected, project_selected)
    let mixed = source_mode_count(
        staged_count > 0,
        repo_selected,
        project_selected,
      ) >
      1
    let has_source = source_selected(
      staged_count > 0,
      repo_selected,
      project_selected,
    )
    let shell_blocked = source_needs_shell_grant(
      has_source,
      app.new_allow_shell.get(),
    )
    let folder_busy = app.folder_busy.get()
    let create_disabled = creating || shell_blocked || mixed || folder_busy
    let create_title = if mixed {
      mixed_sources_error()
    } else if shell_blocked {
      source_shell_consent_error(mode)
    } else if folder_busy {
      "Wait for the folder picker/snapshot to finish"
    } else {
      ""
    }
    let form_children : Array[DomNode] = []
    form_children.push(
      textarea(
        id="new-task",
        class=new_task_class(),
        placeholder="What should this session do?",
        dyn_attrs=[("aria-label", attr_static("Task for the new session"))],
        on=events()
          .input(fn(ev) {
            app.new_task.val = ev.target().as_any()._get("value").to_string()
          })
          .keydown(fn(ev) {
            if ev.key == "Enter" && (ev.ctrlKey || ev.metaKey) {
              ev.preventDefault()
              app.create_new()
            }
          }),
      ) <| [
        text(app.new_task.val),
      ],
    )
    form_children.push(
      input(
        id="new-model",
        class=new_model_class(),
        placeholder="Model (blank = deployment default)",
        dyn_attrs=[("aria-label", attr_static("Model for the new session"))],
        value=app.new_model.val,
        on=events()
          .input(fn(ev) {
            app.new_model.val = ev.target().as_any()._get("value").to_string()
          })
          .keydown(fn(ev) {
            if ev.key == "Enter" && (ev.ctrlKey || ev.metaKey) {
              ev.preventDefault()
              app.create_new()
            }
          }),
      ),
    )
    // Attachments and the Run commands toggle sit between the text fields and the action row.
    for node in files_attach_zone(app) {
      form_children.push(node)
    }
    form_children.push(
      div(class=new_actions_class()) <| [
        button(
          id="create-session",
          class=create_button_class(),
          disabled=create_disabled,
          dyn_attrs=[("title", attr_static(create_title))],
          on=events().click(fn(_) { app.create_new() }),
        ) <| [
          text(create_label),
        ],
        button(
          id="cancel-new",
          class=cancel_button_class(),
          disabled=creating || app.folder_uploading.get(),
          on=events().click(fn(_) { app.cancel_new() }),
        ) <| [
          text("Cancel"),
        ],
      ],
    )
    form_children.push(
      p(class=form_hint_class()) <| [
        text("Ctrl/⌘ + Enter starts the session."),
      ],
    )
    if app.notice.get() != "" {
      form_children.push(notice_node(app))
    } else {
      form_children.push(text(""))
    }
    // Dragging files anywhere over the form stages them, the same as the Attach files picker.
    div(
      id="new-form",
      class=new_form_class(),
      on=events()
        .dragover(fn(ev) { ev.preventDefault() })
        .drop(fn(ev) {
          ev.preventDefault()
          if app.host_files.get() {
            match ev.dataTransfer.to_option() {
              Some(data) => app.add_files(data.get_files())
              None => ()
            }
          }
        }),
    ) <| form_children
  } else {
    div(class=new_zone_class()) <| [
      button(
        id="new-session",
        class=new_button_class(),
        on=events().click(fn(_) { app.open_new() }),
      ) <| [
        text("New session"),
      ],
    ]
  }
}

///|
fn timeline_rows(events : Array[TimelineEvent]) -> Array[DomNode] {
  let rows : Array[DomNode] = []
  for event in events {
    let kind = kind_class(event.kind)
    rows.push(
      li(class=timeline_row_class(kind)) <| [
        span(class=timeline_seq_class()) <| [
          text(event.seq.to_string()),
        ],
        span(class=timeline_kind_class(kind)) <| [
          // The column is a fixed 70 px, so a row whose `kind` the API did not send must still
          // say something: an empty label reads as a rendering bug, not as "unknown".
          text(kind_label(event.kind)),
        ],
        span(class=timeline_detail_class(kind)) <| [
          text(event.detail),
        ],
      ],
    )
  }
  rows
}

///|
/// What the kind column shows: the API's own word, or "unknown" when it sent none. `kind_class`
/// already maps everything unrecognised to the neutral `k-unknown` colour.
fn kind_label(kind : String) -> String {
  if kind == "" {
    "unknown"
  } else {
    kind
  }
}

///|
/// The detail header's title: the task when the list carries one, otherwise the id. The id
/// stays visible in its own line, so this is a display choice, not a loss of identity.
fn session_title(sessions : Array[SessionInfo], id : String) -> String {
  let task = session_task(sessions, id)
  if task == "" {
    id
  } else {
    task
  }
}

///|
fn session_task(sessions : Array[SessionInfo], id : String) -> String {
  for session in sessions {
    if session.id == id {
      return session.task
    }
  }
  ""
}

///|
fn auth_view(app : App) -> DomNode {
  div(class=auth_class()) <| [
    h1(class=auth_title_class()) <| [
      text("Limes console"),
    ],
    p(class=auth_hint_class()) <| [
      text(
        "Paste the console token to connect. It stays in this tab only — never in the URL, " +
        "and it disappears when the tab closes.",
      ),
    ],
    div(class=row_class()) <| [
      input(
        id="token-input",
        class=token_input_class(),
        type_="password",
        placeholder="Console token",
        dyn_attrs=[("aria-label", attr_static("Console bearer token"))],
        value=app.token_draft.val,
        on=events()
          .input(fn(ev) {
            app.token_draft.val = ev.target().as_any()._get("value").to_string()
          })
          .keydown(fn(ev) {
            if ev.key == "Enter" {
              ev.preventDefault()
              app.connect()
            }
          }),
      ),
      button(
        id="connect",
        class=connect_button_class(),
        on=events().click(fn(_) { app.connect() }),
      ) <| [
        text("Connect"),
      ],
    ],
    p(
      id="auth-notice",
      class=auth_notice_class(),
      dyn_attrs=[
        ("aria-live", attr_static("polite")),
        ("aria-atomic", attr_static("true")),
      ],
    ) <| [
      text(app.notice.get()),
    ],
  ]
}

///|
fn loading_view() -> DomNode {
  div(class=auth_class()) <| [
    h1(class=auth_title_class()) <| [
      text("Limes console"),
    ],
    p(class=auth_hint_class()) <| [
      text("Loading sessions…"),
    ],
  ]
}

///|
fn error_view(app : App) -> DomNode {
  div(class=auth_class()) <| [
    h1(class=auth_title_class()) <| [
      text("Limes console"),
    ],
    p(
      id="auth-notice",
      class=auth_notice_class(),
      dyn_attrs=[
        ("aria-live", attr_static("polite")),
        ("aria-atomic", attr_static("true")),
      ],
    ) <| [
      text(app.notice.get()),
    ],
    div(class=row_class()) <| [
      button(
        id="retry",
        class=connect_button_class(),
        on=events().click(fn(_) { app.load_sessions() }),
      ) <| [
        text("Retry"),
      ],
      button(
        id="disconnect",
        class=stop_button_class(),
        on=events().click(fn(_) { app.disconnect() }),
      ) <| [
        text("Use a different token"),
      ],
    ],
  ]
}

///|
fn detail_view(app : App) -> DomNode {
  let sessions = app.sessions.get()
  let selected = app.selected.get()
  let detail = app.detail.get()
  let timeline = app.events.get()
  let body : Array[DomNode] = []
  if selected == "" {
    body.push(
      p(class=view_hint_class()) <| [
        text("Select a session on the left."),
      ],
    )
  } else {
    let confirming = app.confirm_delete.get()
    let deleting = app.deleting.get()
    let meta = app.meta.get()
    let project_id = match meta {
      Some(loaded) => loaded.project_id
      None => ""
    }
    let stop_session_reason = match meta {
      Some(loaded) => stop_session_unavailable(loaded)
      None => ""
    }
    let can_stop_session = match meta {
      Some(loaded) => loaded.stop_session
      None => false
    }
    let delete_label = if deleting {
      "Stopping…"
    } else if confirming {
      "Confirm stop session?"
    } else {
      "Stop session"
    }
    let delete_title = match meta {
      Some(_) => stop_session_reason
      None => "Session details are still loading."
    }
    let title = session_title(sessions, selected)
    body.push(
      div(class=detail_head_class()) <| [
        div(class=detail_title_class()) <| [
          h2(class=detail_head_title_class()) <| [
            text(title),
          ],
          p(class=session_ref_class()) <| [
            text(selected),
          ],
        ],
        div(class=detail_actions_class()) <| [
          files_toggle_button(app),
          button(
            id="delete-session",
            class=detail_delete_class(confirming),
            disabled=deleting || !can_stop_session,
            dyn_attrs=[("title", attr_static(delete_title))],
            on=events().click(fn(_) { app.request_delete() }),
          ) <| [
            text(delete_label),
          ],
        ],
      ],
    )
    // P1b: a session created from a saved project shows its name (or the id when the project
    // is not loaded / was deleted) as a link into the Projects view.
    if project_id != "" {
      body.push(
        p(class=meta_project_tag_class()) <| [
          button(
            id="project-tag",
            class=project_link_class(),
            dyn_attrs=[
              ("title", attr_static("Open Projects")),
              ("data-project-id", attr_static(project_id)),
            ],
            on=events().click(fn(_) { app.open_projects() }),
          ) <| [
            text("project: " + project_label(app.projects.get(), project_id)),
          ],
        ],
      )
    }
    // File sources are a capability of the console, not of the session: say why the Files
    // control is off once `/api/host` has answered no.
    if !app.host_files.get() {
      body.push(
        p(id="files-unavailable", class=view_hint_class()) <| [
          text(files_unavailable_text()),
        ],
      )
    }
    if stop_session_reason != "" {
      body.push(
        p(id="stop-session-hint", class=view_hint_class()) <| [
          text(stop_session_reason),
        ],
      )
    }
    match meta {
      Some(meta) => {
        let state = if meta.running { "running" } else { meta.status }
        let loop_note = if meta.harness == "" {
          ""
        } else {
          " · loop " + meta.harness
        }
        body.push(
          p(class=meta_class()) <| [
            text(
              state +
              " · " +
              meta.turns.to_string() +
              " turns · $" +
              money(meta.cost_usd) +
              loop_note,
            ),
          ],
        )
        // The effective gateway upstream this deployment configured when it launched the
        // session. Absent for CLI sessions and pre-field launch records.
        if meta.endpoint != "" {
          body.push(
            p(class=meta_endpoint_class()) <| [
              text(meta.endpoint),
            ],
          )
        }
        // Failure evidence is shown, never retried: the UI only renders what the launcher
        // reported (Pod phase, container states, recent events); starting again stays a
        // person's action through the New form.
        if meta.has_diagnostics {
          let block : Array[DomNode] = []
          block.push(
            p(class=failure_head_class()) <| [
              text(meta.failure_header),
            ],
          )
          if meta.failure_containers.length() > 0 {
            let rows : Array[DomNode] = []
            for line in meta.failure_containers {
              rows.push(
                li(class=failure_subtask_class()) <| [
                  text(line),
                ],
              )
            }
            block.push(
              p(class=subtasks_label_class()) <| [
                text("containers"),
              ],
            )
            block.push(ul(class=diagnostics_list_class("containers")) <| rows)
          }
          if meta.failure_events.length() > 0 {
            let rows : Array[DomNode] = []
            for line in meta.failure_events {
              rows.push(
                li(class=failure_subtask_class()) <| [
                  text(line),
                ],
              )
            }
            block.push(
              p(class=subtasks_label_class()) <| [
                text("recent pod events"),
              ],
            )
            block.push(ul(class=diagnostics_list_class("events")) <| rows)
          } else {
            block.push(
              p(class=failure_hint_class()) <| [
                text("no recent pod events were reported"),
              ],
            )
          }
          body.push(div(class=failure_class()) <| block)
        }
        if meta.summary != "" {
          body.push(
            p(class=summary_class()) <| [
              text(meta.summary),
            ],
          )
        }
        // Which loop ran each delegated subtask: the choice the model made, visible instead
        // of living only in the transcript and the ledger.
        if meta.subtasks.length() > 0 {
          let rows : Array[DomNode] = []
          for task in meta.subtasks {
            let which = if task.harness == "" {
              task.kind
            } else {
              task.kind + " · " + task.harness
            }
            rows.push(
              li(class=subtask_class()) <| [
                text(which + " · " + task.state),
              ],
            )
          }
          body.push(
            p(class=subtasks_label_class()) <| [
              text("subtasks"),
            ],
          )
          body.push(ul(class=subtasks_list_class()) <| rows)
        }
      }
      None => ()
    }
    if detail == "loading" && timeline.length() == 0 {
      body.push(
        p(class=view_hint_class()) <| [
          text("Loading events…"),
        ],
      )
    } else if detail == "error" {
      body.push(
        p(class=notice_class(false)) <| [
          text("Could not load this timeline."),
        ],
      )
      body.push(
        button(
          id="retry-events",
          class=connect_button_class(),
          on=events().click(fn(_) { app.load_events() }),
        ) <| [
          text("Retry"),
        ],
      )
    } else if timeline.length() == 0 {
      body.push(
        p(class=view_hint_class()) <| [
          text("No events yet."),
        ],
      )
    }
    let rows = timeline_rows(timeline)
    body.push(
      ul(
        id="timeline",
        class=timeline_class(),
        dyn_attrs=[("aria-label", attr_static("Session timeline"))],
      ) <| rows,
    )
  }
  div(id="detail-body", class=pane_class()) <| body
}

///|
/// A SHA-256 digest shortened for display: the first 12 characters plus `…` when it is longer,
/// otherwise the digest unchanged (so an empty or short value is not padded or cut).
fn short_digest(digest : String) -> String {
  if digest.length() > 12 {
    digest[:12].to_owned() + "…"
  } else {
    digest
  }
}

///|
/// The `allowedSessions` line: `null`/absent means every session, `[]` means nobody, and a list
/// names the sessions. This is display text only — the API already made the policy decision.
fn allowlist_text(allowed : Array[String]?) -> String {
  match allowed {
    None => "allowed sessions: every session"
    Some(ids) =>
      if ids.length() == 0 {
        "allowed sessions: none"
      } else {
        "allowed sessions: " + ids.join(", ")
      }
  }
}

///|
/// The `#tools-toggle` label: just `Tools` until a successful load tells us how many there are,
/// and still `Tools` when the console answered 404 (unsupported, so there is no count to show).
fn tools_label(loaded : Bool, unsupported : Bool, count : Int32) -> String {
  if loaded && !unsupported {
    "Tools (" + count.to_string() + ")"
  } else {
    "Tools"
  }
}

///|
/// One tool artifact card, in the registry's order. Every field goes in as text; the JSON blocks
/// (`permissions`, `inputSchema`) are stringified, never interpreted as HTML.
fn tool_card(tool : ToolArtifact) -> DomNode {
  let parts : Array[DomNode] = []
  parts.push(
    div(class=tool_head_class()) <| [
      span(class=tool_name_class()) <| [
        text(tool.name),
      ],
      span(class=tool_version_class()) <| [
        text("v" + tool.version),
      ],
      span(class=tool_visibility_class(tool.visibility)) <| [
        text(tool.visibility),
      ],
    ],
  )
  if tool.description != "" {
    parts.push(
      p(class=tool_description_class()) <| [
        text(tool.description),
      ],
    )
  }
  parts.push(
    p(class=tool_server_class()) <| [
      text("via MCP server " + tool.server),
    ],
  )
  parts.push(
    p(class=tool_digests_class()) <| [
      span(
        class=tool_digest_class(),
        dyn_attrs=[("title", attr_static(tool.wasm_sha256))],
      ) <| [
        text("wasm " + short_digest(tool.wasm_sha256)),
      ],
      span(
        class=tool_digest_class(),
        dyn_attrs=[("title", attr_static(tool.source_sha256))],
      ) <| [
        text("source " + short_digest(tool.source_sha256)),
      ],
    ],
  )
  parts.push(
    p(class=tool_permissions_class()) <| [
      text("requested permissions: " + tool.permissions.stringify()),
    ],
  )
  parts.push(
    p(class=tool_allowlist_class()) <| [
      text(allowlist_text(tool.allowed_sessions)),
    ],
  )
  parts.push(
    details(class=tool_schema_class()) <| [
      summary(class=tool_schema_summary_class()) <| [
        text("input schema"),
      ],
      pre(class=tool_schema_json_class()) <| [
        text(tool.input_schema.stringify()),
      ],
    ],
  )
  li(
    class=tool_card_class(),
    // `data-tool` is what a test or a person greps for; `data-runtime` carries the artifact's
    // runtime (e.g. `moonrun-v1`) without adding a line the card contract does not ask for.
    dyn_attrs=[
      ("data-tool", attr_static(tool.name)),
      ("data-runtime", attr_static(tool.runtime)),
    ],
  ) <| parts
}

///|
/// The right pane's Tool artifacts view (read-only): the registry's metadata, fetched lazily
/// from `GET /api/tools`. The same body states are rendered by `show` and the cards by
/// `for_each`, so a load, refresh or error patches the existing `#tools-view` root instead of
/// rebuilding the page. Exactly one body is visible, in priority order: error, unsupported
/// (a 404 from an older console), loading, empty, or the cards.
fn tools_view(app : App) -> DomNode {
  let artifacts = fn() { app.tools.get() }
  let loaded = fn() { app.tools_loaded.get() }
  let loading = fn() { app.tools_loading.get() }
  let error = fn() { app.tools_error.get() }
  let unsupported = fn() { app.tools_unsupported.get() }
  let has_rows = fn() { artifacts().length() > 0 }
  let children : Array[DomNode] = [
    div(class=tools_head_class()) <| [
      h2(class=pane_head_title_class()) <| [
        text("Tool artifacts"),
      ],
      span(id="tools-count", class=count_class()) <| [
        reactive_text(fn() { artifacts().length().to_string() }),
      ],
      action_button(
        "tools-refresh",
        tools_head_cancel_class(),
        fn() { "Refresh" },
        loading,
        fn() { app.refresh_tools() },
      ),
    ],
    dynamic_hint(
      "tools-error",
      notice_class(false),
      fn() { error() != "" },
      error,
    ),
    dynamic_hint(
      "tools-empty",
      view_hint_class(),
      fn() { error() == "" && unsupported() },
      fn() {
        "This console does not expose tool artifacts (GET /api/tools returned 404)."
      },
    ),
    dynamic_hint(
      "tools-loading",
      view_hint_class(),
      fn() { error() == "" && !unsupported() && (loading() || !loaded()) },
      fn() { "Loading tool artifacts…" },
    ),
    dynamic_hint(
      "tools-empty",
      view_hint_class(),
      fn() {
        error() == "" && !unsupported() && !loading() && loaded() && !has_rows()
      },
      fn() {
        "No tool artifacts are registered in this console's MCP registry."
      },
    ),
    card_list(
      "tools",
      tools_list_class(),
      fn() {
        error() == "" && !unsupported() && !loading() && loaded() && has_rows()
      },
      artifacts,
      fn(artifact, _) { tool_card(artifact) },
    ),
  ]
  pane_frame("tools-view", tools_view_class(), children)
}

///|
/// The non-blocking connection-health banner. Always rendered so an empty signal simply
/// hides it through CSS; `aria-live` announces an outage without stealing focus.
fn connection_banner(app : App) -> DomNode {
  p(
    id="connection-banner",
    class=connection_class(),
    dyn_attrs=[
      ("aria-live", attr_static("polite")),
      ("aria-atomic", attr_static("true")),
    ],
  ) <| [
    text(app.connection.get()),
  ]
}

///|
/// The message composer and the two person actions. Every button is disabled until the
/// selected session's detail (and therefore its capabilities) has loaded; Send follows
/// `send_message`, Stop command follows `stop_command` and a running session.
fn say_bar(app : App) -> DomNode {
  let meta = app.meta.get()
  let can_send = match meta {
    Some(loaded) => loaded.send_message
    None => false
  }
  let can_stop_command = match meta {
    Some(loaded) => loaded.stop_command && loaded.running
    None => false
  }
  let loading_title = "Session details are still loading."
  let send_title = match meta {
    Some(loaded) => if can_send { "" } else { send_unavailable(loaded) }
    None => loading_title
  }
  let stop_title = match meta {
    Some(loaded) =>
      if can_stop_command {
        ""
      } else {
        stop_command_unavailable(loaded)
      }
    None => loading_title
  }
  // "Attach file": human files are read by the agent while it runs, so the session must be able
  // to receive human input and be running (and the console serve file sources). The control is
  // disabled with the reason in its title; while a batch is uploading/attaching it is disabled
  // so the two-step uploads stay sequential and a batch cannot overlap.
  let attach_reason = match meta {
    Some(loaded) => human_attach_unavailable(loaded, app.host_files.get())
    None => loading_title
  }
  let attach_disabled = attach_reason != "" || app.human_attaching.get()
  let attach_title = if attach_reason != "" {
    attach_reason
  } else if app.human_attaching.get() {
    "Attaching files…"
  } else {
    "Attach a file for the agent to read at /human/files/…"
  }
  div(class=say_class()) <| [
    input(
      id="say-input",
      class=say_input_class(),
      placeholder="say something to this session",
      // A placeholder is not a name: a screen reader has to hear what this box is for.
      dyn_attrs=[
        ("aria-label", attr_static("Message to send to this session")),
        ("title", attr_static(send_title)),
      ],
      value=app.draft.val,
      disabled=!can_send,
      on=events().input(fn(ev) {
        app.draft.val = ev.target().as_any()._get("value").to_string()
      }),
    ),
    button(
      id="human-attach",
      class=human_attach_class(),
      disabled=attach_disabled,
      dyn_attrs=[
        ("title", attr_static(attach_title)),
        ("aria-label", attr_static("Attach file")),
      ],
      on=events().click(fn(_) { open_file_input("human-file-input") }),
    ) <| [
      text("Attach file"),
    ],
    input(
      id="human-file-input",
      class=human_file_input_class(),
      type_="file",
      disabled=attach_disabled,
      dyn_attrs=[
        ("multiple", attr_static("multiple")),
        (
          "aria-label",
          attr_static("Attach files to this session's human channel"),
        ),
      ],
      on=events().change(fn(ev) {
        let files : Array[@js.Any] = @core.array_from(
          ev.target().as_any()._get("files"),
        )
        // Clear the native value so picking the same file again fires change after a failure.
        ev.target().as_any()._set("value", @js.any(""))
        app.add_human_files(files)
      }),
    ),
    button(
      id="send",
      class=send_button_class(),
      disabled=!can_send,
      dyn_attrs=[("title", attr_static(send_title))],
      on=events().click(fn(_) { app.send() }),
    ) <| [
      text("Send"),
    ],
    button(
      id="stop",
      class=stop_button_class(),
      disabled=!can_stop_command,
      dyn_attrs=[("title", attr_static(stop_title))],
      on=events().click(fn(_) { app.stop_session() }),
    ) <| [
      text("Stop command"),
    ],
  ]
}

///|
/// Small visible hints under the composer explaining why Send or Stop command is disabled.
fn action_hints(app : App) -> DomNode {
  match app.meta.get() {
    Some(meta) => {
      let hints : Array[String] = []
      let send_hint = send_unavailable(meta)
      if send_hint != "" {
        hints.push(send_hint)
      }
      let stop_hint = stop_command_unavailable(meta)
      if stop_hint != "" {
        hints.push(stop_hint)
      }
      let text_value = join_hints(hints)
      if text_value == "" {
        text("")
      } else {
        p(id="action-hint", class=hint_class()) <| [
          text(text_value),
        ]
      }
    }
    None => text("")
  }
}

///|
fn main_view(app : App) -> DomNode {
  let sessions = app.sessions.get()
  // The right pane: the connection banner and the action notice are always above whichever
  // view is showing; the Tool artifacts panel replaces the session detail, composer and action
  // hints while it is open, and the session list stays visible and selectable beside it.
  let right : Array[DomNode] = [
    // Background-poll health is its own non-blocking line, separate from the action notice
    // below: a failed poll never hides what an action just reported.
    connection_banner(app),
  ]
  // While the New form is open its notice lives in the form; otherwise this is the one notice
  // for the main screen, above the scrolling pane so an action's result is visible without
  // scrolling.
  if !(app.new_open.get() && app.notice.get() != "") {
    right.push(notice_node(app))
  }
  if app.show_tools.get() {
    right.push(tools_view(app))
  } else if app.show_files.get() {
    // Files replaces the detail/composer the same way Tools does; the session list, the
    // connection banner and the notice stay around it.
    right.push(files_view(app))
  } else if app.show_projects.get() {
    // Projects replaces the detail/composer too; the sidebar stays selectable beside it.
    right.push(projects_view(app))
  } else if app.show_proposals.get() {
    // The person's view for model-proposed tools (ADR 0033); separate from Tools artifacts.
    right.push(proposals_view(app))
  } else if app.show_providers.get() {
    // ADR 0035: person-managed registries. Providers, MCP, Skills and Toolhost share the
    // right pane with the views above; the session list stays selectable beside them.
    right.push(providers_view(app))
  } else if app.show_mcp.get() {
    right.push(mcp_view(app))
  } else if app.show_skills.get() {
    right.push(skills_view(app))
  } else if app.show_toolhost.get() {
    right.push(toolhost_view(app))
  } else {
    right.push(detail_view(app))
    right.push(say_bar(app))
    right.push(human_files_view(app))
    right.push(action_hints(app))
  }
  div(class=app_class()) <| [
    section(id="session-list", class=session_list_class()) <| [
      div(class=list_head_class()) <| [
        h1(class=list_title_class()) <| [
          text("Sessions"),
        ],
        span(class=count_class()) <| [
          text(sessions.length().to_string()),
        ],
      ],
      new_session_zone(app),
      ul(
        id="sessions",
        class=sessions_list_class(),
        dyn_attrs=[("aria-label", attr_static("Sessions"))],
      ) <| session_rows(app),
      // After the session list and before the token link: opening the tools view keeps the
      // list visible, so the toggle sits with the list it belongs beside.
      button(
        id="tools-toggle",
        class=tools_toggle_class(app.show_tools.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_tools.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_tools() }),
      ) <| [
        reactive_text(fn() {
          tools_label(
            app.tools_loaded.get(),
            app.tools_unsupported.get(),
            app.tools.get().length(),
          )
        }),
      ],
      // Projects sits beside Tools in the sidebar; opening it keeps the list visible.
      button(
        id="projects-toggle",
        class=projects_toggle_class(app.show_projects.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_projects.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_projects() }),
      ) <| [
        text("Projects"),
      ],
      // Model-proposed tools (ADR 0033): the person's capability-grant view, beside
      // Tools/Projects in the sidebar.
      button(
        id="proposals-toggle",
        class=proposals_toggle_class(app.show_proposals.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_proposals.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_proposals() }),
      ) <| [
        text("Proposals"),
      ],
      // ADR 0035 (v0.21.0): person-managed registries. Providers, MCP, Skills and Toolhost
      // sit beside each other in the sidebar; opening one closes the other views.
      button(
        id="providers-toggle",
        class=registry_toggle_class(
          "providers-toggle",
          app.show_providers.get(),
        ),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_providers.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_providers() }),
      ) <| [
        text("Providers"),
      ],
      button(
        id="mcp-toggle",
        class=registry_toggle_class("mcp-toggle", app.show_mcp.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_mcp.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_mcp() }),
      ) <| [
        text("MCP"),
      ],
      button(
        id="skills-toggle",
        class=registry_toggle_class("skills-toggle", app.show_skills.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_skills.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_skills() }),
      ) <| [
        text("Skills"),
      ],
      button(
        id="toolhost-toggle",
        class=registry_toggle_class("toolhost-toggle", app.show_toolhost.get()),
        dyn_attrs=[
          (
            "aria-pressed",
            attr_static(if app.show_toolhost.get() { "true" } else { "false" }),
          ),
        ],
        on=events().click(fn(_) { app.toggle_toolhost() }),
      ) <| [
        text("Toolhost"),
      ],
      button(
        id="disconnect",
        class=link_class(),
        on=events().click(fn(_) { app.disconnect() }),
      ) <| [
        text("Use a different token"),
      ],
    ],
    section(class=detail_host_class()) <| right,
  ]
}

///|
fn main {
  let doc = @doc.document()
  match doc.getElementById("app") {
    Some(el) => {
      let restored = read_token()
      let app : App = {
        el,
        token: signal(restored),
        phase: signal(if restored == "" { "need-token" } else { "loading" }),
        sessions: signal([]),
        selected: signal(""),
        events: signal([]),
        detail: signal("idle"),
        meta: signal(None),
        notice: signal(""),
        notice_ok: signal(false),
        connection: signal(""),
        show_tools: signal(false),
        tools: signal([]),
        tools_loaded: signal(false),
        tools_loading: signal(false),
        tools_error: signal(""),
        tools_unsupported: signal(false),
        new_open: signal(false),
        new_task: Ref(""),
        new_model: Ref(""),
        creating: signal(false),
        host_files: signal(false),
        host_loaded: signal(false),
        host_bridge: signal(None),
        host_bridge_note: signal(""),
        folder_grant: signal(None),
        folder_busy: signal(false),
        folder_uploading: signal(false),
        folder_progress: signal(""),
        folder_error: signal(""),
        folder_seq: Ref(0),
        save_open: signal(false),
        save_candidates: signal([]),
        save_loading: signal(false),
        save_picking: signal(false),
        save_busy: signal(false),
        save_grant: signal(None),
        save_destination: signal(""),
        save_warning: signal(""),
        save_force: signal(false),
        save_error: signal(""),
        save_result: signal(""),
        save_seq: Ref(0),
        save_load_pending: Ref(0),
        save_load_artifacts: Ref([]),
        save_load_changed: Ref([]),
        save_load_error: Ref(""),
        staged: signal([]),
        upload_progress: signal(""),
        new_allow_shell: signal(false),
        human_staged: signal([]),
        human_attaching: signal(false),
        human_progress: signal(""),
        human_files: signal([]),
        human_batch_attached: Ref(0),
        human_batch_last: Ref(""),
        human_batch_error: Ref(""),
        new_repo_url: Ref(""),
        new_repo_ref: Ref(""),
        new_repo_selected: signal(false),
        new_project: signal(""),
        show_projects: signal(false),
        projects: signal([]),
        projects_loaded: signal(false),
        projects_loading: signal(false),
        projects_error: signal(""),
        project_name: Ref(""),
        project_url: Ref(""),
        project_ref: Ref(""),
        project_instructions: Ref(""),
        project_saving: signal(false),
        show_proposals: signal(false),
        proposals: signal([]),
        proposals_loaded: signal(false),
        proposals_loading: signal(false),
        proposals_error: signal(""),
        proposal_scopes: Ref([]),
        proposal_reasons: Ref([]),
        proposal_acting: signal(""),
        show_providers: signal(false),
        providers: signal([]),
        providers_loaded: signal(false),
        providers_loading: signal(false),
        providers_error: signal(""),
        provider_acting: signal(""),
        provider_form_open: signal(false),
        provider_editing: signal(""),
        provider_name: Ref(""),
        provider_base: Ref(""),
        provider_style: Ref("auto"),
        provider_key: Ref(""),
        provider_make_default: signal(false),
        show_mcp: signal(false),
        mcp_servers: signal([]),
        mcp_loaded: signal(false),
        mcp_loading: signal(false),
        mcp_error: signal(""),
        mcp_acting: signal(""),
        mcp_form_open: signal(false),
        mcp_editing: signal(""),
        mcp_name: Ref(""),
        mcp_url: Ref(""),
        mcp_auth_header: Ref("authorization"),
        mcp_key: Ref(""),
        mcp_tools: Ref(""),
        mcp_sessions_text: Ref(""),
        mcp_enabled: signal(true),
        show_skills: signal(false),
        skills: signal([]),
        skills_loaded: signal(false),
        skills_loading: signal(false),
        skills_error: signal(""),
        skills_acting: signal(""),
        skill_url: Ref(""),
        skill_ref: Ref(""),
        skill_name: Ref(""),
        show_toolhost: signal(false),
        toolhost: signal(None),
        toolhost_loaded: signal(false),
        toolhost_loading: signal(false),
        toolhost_error: signal(""),
        toolhost_acting: signal(""),
        push_branch: Ref(""),
        pushing: signal(false),
        patch_exporting: signal(false),
        show_files: signal(false),
        files_tab: signal("sources"),
        files_session: signal(""),
        files_error: signal(""),
        files_loading: signal(false),
        sources: signal([]),
        sources_loaded: signal(false),
        workspace: signal(None),
        workspace_loaded: signal(false),
        artifacts: signal([]),
        artifacts_loaded: signal(false),
        diff_text: signal(""),
        diff_loaded: signal(false),
        preview: signal(empty_preview()),
        preview_url: Ref(""),
        files_tab_user: Ref(false),
        confirm_delete: signal(false),
        deleting: signal(false),
        delete_timer: Ref(None),
        token_draft: Ref(restored),
        draft: Ref(""),
        last_seq: Ref(-1),
        poll: Ref(None),
        polling: Ref(false),
        facts_poll: Ref(None),
        list_poll: Ref(None),
        list_polling: Ref(false),
        shown_selected: Ref(""),
        focus_after: Ref(if restored == "" { "token-input" } else { "" }),
      }
      // The generated Luna CSS styles live in the page head, outside `#app` (which every repaint
      // replaces), injected once as `<style id="luna-css">`.
      install_luna_styles()
      let _ = effect(fn() { app.render() })
      // A token kept by this tab was restored above: load without asking again.
      if restored != "" {
        app.load_sessions()
      }
    }
    None => println("console: no #app element")
  }
}
