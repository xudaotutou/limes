///|
/// The person's **Retention** view: what `GET /api/retention` says the next sweep would remove
/// from `<home>/ephemeral` and the explicit, confirmed `POST /api/retention/prune` action.
///
/// Prune removes only expired ephemeral data (the console never deletes session records,
/// human files or sources); it is a token-holder action and disabled while the console reports
/// `enabled: false` (retention days 0). The view adds no policy: it presents the report and
/// the console's own errors, and asks twice before sending the prune (the same two-step
/// confirmation the session Stop button uses). No polling and no automatic prune.

///|
/// One expiring ephemeral entry from `GET /api/retention`: which session it belongs to, the
/// path under the ephemeral root, its last-modified time, age and size.
struct RetentionCandidate {
  session : String
  path : String
  last_modified : Int64
  age_days : Int32
  bytes : Double
}

///|
/// `GET /api/retention`: the candidate list and the policy facts (`days`, `enabled`, `cutoff`,
/// `root`). `cutoff` is the Unix-seconds boundary (0 when the console did not send one).
struct RetentionReport {
  candidates : Array[RetentionCandidate]
  cutoff : Int64
  days : Int32
  enabled : Bool
  root : String
}

///|
/// `POST /api/retention/prune`: what the sweep removed and any per-entry errors. `removed` is
/// the list of removed paths; `bytes_freed` is the time size of the removed data.
struct RetentionPruneResult {
  bytes_freed : Double
  cutoff : Int64
  days : Int32
  errors : Array[String]
  removed : Array[String]
}

///|
/// One integer field (Unix seconds / byte count). A missing or mistyped value is 0.
fn retention_json_int64(data : Json, key : String) -> Int64 {
  match data {
    Object(m) =>
      match m.get(key) {
        Some(Number(n, ..)) => n.to_int64()
        _ => 0L
      }
    _ => 0L
  }
}

///|
/// A string-array field (`errors`, `removed`): only strings are kept, in order.
fn retention_string_array(data : Json, key : String) -> Array[String] {
  let out : Array[String] = []
  match json_field(data, key) {
    Array(items) =>
      for item in items {
        match item {
          String(value) => out.push(value)
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// The `candidates` array of a retention report. Non-object entries are skipped; a missing or
/// mistyped field is the empty list.
fn parse_retention_candidates(data : Json) -> Array[RetentionCandidate] {
  let out : Array[RetentionCandidate] = []
  match json_field(data, "candidates") {
    Array(items) =>
      for item in items {
        match item {
          Object(_) =>
            out.push({
              session: json_string(item, "session"),
              path: json_string(item, "path"),
              last_modified: retention_json_int64(item, "last_modified"),
              age_days: json_int(item, "age_days"),
              bytes: json_double(item, "bytes"),
            })
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// `GET /api/retention` — a JSON object with the candidate list and facts (a non-object or
/// non-JSON body is `None` rather than a ghost report).
fn parse_retention(body : String) -> RetentionReport? {
  let data = parse_json(body)
  match data {
    Object(_) =>
      Some({
        candidates: parse_retention_candidates(data),
        cutoff: retention_json_int64(data, "cutoff"),
        days: json_int(data, "days"),
        enabled: json_bool(data, "enabled"),
        root: json_string(data, "root"),
      })
    _ => None
  }
}

///|
/// `POST /api/retention/prune` — the removed paths, bytes freed and per-entry errors; `None`
/// for a non-object answer.
fn parse_retention_prune(body : String) -> RetentionPruneResult? {
  let data = parse_json(body)
  match data {
    Object(_) =>
      Some({
        bytes_freed: json_double(data, "bytes_freed"),
        cutoff: retention_json_int64(data, "cutoff"),
        days: json_int(data, "days"),
        errors: retention_string_array(data, "errors"),
        removed: retention_string_array(data, "removed"),
      })
    _ => None
  }
}

///|
/// The report's days fact (direct field read).
fn retention_report_days_text(report : RetentionReport) -> String {
  retention_days_text(report.days)
}

///|
/// The report's cutoff fact (direct field read).
fn retention_report_cutoff_text(report : RetentionReport) -> String {
  retention_cutoff_text(report.cutoff)
}

///|
/// The retention summary's days fact.
fn retention_days_text(days : Int32) -> String {
  "days: " + days.to_string()
}

///|
/// The retention summary's enabled fact.
fn retention_enabled_text(enabled : Bool) -> String {
  if enabled {
    "enabled: yes"
  } else {
    "enabled: no (retention is off)"
  }
}

///|
/// The retention summary's cutoff fact: a Unix-seconds boundary rendered in UTC, or a dash
/// when the console sent 0/none.
fn retention_cutoff_text(cutoff : Int64) -> String {
  if cutoff <= 0L {
    "cutoff: —"
  } else {
    "cutoff: " + epoch_text(cutoff)
  }
}

///|
/// The retention summary's root fact.
fn retention_root_text(root : String) -> String {
  if root == "" {
    "root: —"
  } else {
    "root: " + root
  }
}

///|
/// One candidate's age fact.
fn retention_age_text(age_days : Int32) -> String {
  "age: " + age_days.to_string() + " days"
}

///|
/// One candidate's size fact (the shared byte formatting).
fn retention_bytes_text(bytes : Double) -> String {
  "bytes: " + size_text(bytes)
}

///|
/// One candidate's last-modified fact.
fn retention_modified_text(last_modified : Int64) -> String {
  if last_modified <= 0L {
    "modified: —"
  } else {
    "modified: " + epoch_text(last_modified)
  }
}

///|
/// The prune result's own policy facts (the cutoff and days the sweep used).
fn retention_result_policy_text(result : RetentionPruneResult) -> String {
  "days: " +
  result.days.to_string() +
  " · " +
  retention_cutoff_text(result.cutoff)
}

///|
/// The prune result's summary line.
fn retention_result_summary_text(result : RetentionPruneResult) -> String {
  "removed " +
  result.removed.length().to_string() +
  " item(s), freed " +
  size_text(result.bytes_freed)
}

///|
/// The prune result's removed-names line (honest "none" when the sweep removed nothing).
fn retention_removed_text(result : RetentionPruneResult) -> String {
  if result.removed.length() == 0 {
    "removed: none"
  } else {
    "removed: " + result.removed.join(", ")
  }
}

///|
/// The prune result's errors line.
fn retention_errors_text(result : RetentionPruneResult) -> String {
  if result.errors.length() == 0 {
    "errors: none"
  } else {
    "errors: " + result.errors.join("; ")
  }
}

///|
/// The success notice for a prune: the count and bytes freed, with any per-entry errors
/// called out as a failure sentence.
fn retention_prune_notice(result : RetentionPruneResult) -> (String, Bool) {
  if result.errors.length() > 0 {
    ("retention prune finished with errors: " + result.errors.join("; "), false)
  } else {
    (
      "retention prune removed " +
      result.removed.length().to_string() +
      " item(s), freed " +
      size_text(result.bytes_freed),
      true,
    )
  }
}

// ---------------------------------------------------------------------------------------
// App state and actions
// ---------------------------------------------------------------------------------------

///|
/// Drop the prune confirmation and cancel its timer, if one is pending.
fn App::reset_retention_confirm(self : App) -> Unit {
  self.retention_confirm.set(false)
  match self.retention_timer.val {
    Some(timer) => {
      @js.clearTimeout(timer)
      self.retention_timer.val = None
    }
    None => ()
  }
}

///|
/// Forget the retention view, report and prune result (disconnect / token rejection).
fn App::reset_retention_state(self : App) -> Unit {
  self.reset_retention_confirm()
  self.show_retention.set(false)
  self.retention_report.set(None)
  self.retention_loaded.set(false)
  self.retention_loading.set(false)
  self.retention_error.set("")
  self.retention_acting.set(false)
  self.retention_result.set(None)
}

///|
/// Open the Retention view and load `GET /api/retention`.
fn App::open_retention(self : App) -> Unit {
  self.close_files()
  self.show_tools.set(false)
  self.show_projects.set(false)
  self.show_proposals.set(false)
  self.close_registry_views()
  self.show_retention.set(true)
  self.retention_error.set("")
  self.retention_result.set(None)
  self.load_retention()
}

///|
/// The sidebar's Retention button.
fn App::toggle_retention(self : App) -> Unit {
  if self.show_retention.get() {
    self.show_retention.set(false)
    self.reset_retention_confirm()
    return
  }
  self.open_retention()
}

///|
/// `GET /api/retention` — the report the view renders. A 401 returns to the token form; any
/// other failure is shown in the view's error line (Refresh retries).
fn App::load_retention(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.retention_loading.get() {
    return
  }
  self.retention_loading.set(true)
  self.retention_error.set("")
  request(
    "GET",
    "/api/retention",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.retention_loading.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        match parse_retention(reply) {
          Some(report) => {
            self.retention_report.set(Some(report))
            self.retention_loaded.set(true)
            self.retention_error.set("")
          }
          None =>
            self.retention_error.set(
              "could not read the retention report: unexpected response",
            )
        }
        return
      }
      self.retention_error.set(
        registry_error_text("load retention", status, reply),
      )
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.retention_loading.set(false)
      self.retention_error.set(registry_network_text("load retention", message))
    },
  )
}

///|
/// The Prune button. The first click only asks ("Confirm prune…"); a second click within 3 s
/// sends the POST, and the timer puts the button back otherwise. Disabled while a report is
/// loading/absent, retention is disabled, or an action is in flight.
fn App::request_retention_prune(self : App) -> Unit {
  if self.retention_acting.get() || self.retention_loading.get() {
    return
  }
  match self.retention_report.get() {
    Some(report) => if !report.enabled { return }
    None => return
  }
  if self.retention_confirm.get() {
    self.prune_retention()
    return
  }
  self.reset_retention_confirm()
  self.retention_confirm.set(true)
  let timer = @js.setTimeout(
    fn() {
      self.retention_confirm.set(false)
      self.retention_timer.val = None
    },
    3000,
  )
  self.retention_timer.val = Some(timer)
}

///|
/// `POST /api/retention/prune` (no body) — run the sweep after the second confirmation. On
/// success the result is shown in the view, announced, and the report is reloaded in place;
/// errors keep the last report and show the console's sentence.
fn App::prune_retention(self : App) -> Unit {
  let token = self.token.get()
  if token == "" || self.retention_acting.get() || self.retention_loading.get() {
    return
  }
  match self.retention_report.get() {
    Some(report) => if !report.enabled { return }
    None => return
  }
  self.reset_retention_confirm()
  self.retention_acting.set(true)
  self.clear_notice()
  request(
    "POST",
    "/api/retention/prune",
    token,
    None,
    fn(status, reply) {
      if self.token.get() != token {
        return
      }
      self.retention_acting.set(false)
      if status == 401 {
        self.reject_token()
        return
      }
      if status == 200 {
        match parse_retention_prune(reply) {
          Some(result) => {
            let (text, ok) = retention_prune_notice(result)
            self.retention_result.set(Some(result))
            self.say(text, ok~)
            self.load_retention()
          }
          None =>
            self.say("could not read the prune result: unexpected response")
        }
        return
      }
      self.say(registry_error_text("prune expired data", status, reply))
    },
    fn(message) {
      if self.token.get() != token {
        return
      }
      self.retention_acting.set(false)
      self.say(registry_network_text("prune expired data", message))
    },
  )
}

// ---------------------------------------------------------------------------------------
// View
// ---------------------------------------------------------------------------------------

///|
/// One candidate row: session, path, age days, size and last modified. Every field is plain
/// text; the list is `for_each` over the report's candidates so a reload patches the rows.
fn retention_candidate_card(
  index : Int32,
  candidate : RetentionCandidate,
) -> DomNode {
  let children : Array[DomNode] = [
    span(id="retention-path-" + index.to_string(), class=registry_url_class()) <| [
      text(candidate.path),
    ],
    div(class=registry_facts_class()) <| [
      span(
        id="retention-session-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text("session: " + candidate.session),
      ],
      span(id="retention-age-" + index.to_string(), class=registry_fact_class()) <| [
        text(retention_age_text(candidate.age_days)),
      ],
      span(
        id="retention-bytes-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(retention_bytes_text(candidate.bytes)),
      ],
      span(
        id="retention-modified-" + index.to_string(),
        class=registry_fact_class(),
      ) <| [
        text(retention_modified_text(candidate.last_modified)),
      ],
    ],
  ]
  list_card(
    "retention-candidate-" + index.to_string(),
    registry_card_class(false),
    candidate.path,
    [("data-session", candidate.session), ("data-path", candidate.path)],
    children,
  )
}

///|
/// The right pane's Retention view: summary facts (days/enabled/cutoff/root), the candidate
/// list, loading/empty/error states and the two-step Prune action with its result facts.
fn retention_view(app : App) -> DomNode {
  let report = fn() { app.retention_report.get() }
  let loaded = fn() { app.retention_loaded.get() }
  let loading = fn() { app.retention_loading.get() }
  let error = fn() { app.retention_error.get() }
  let acting = fn() { app.retention_acting.get() }
  let confirming = fn() { app.retention_confirm.get() }
  let result = fn() { app.retention_result.get() }
  let candidates = fn() {
    match report() {
      Some(value) => value.candidates
      None => []
    }
  }
  let report_value = fn() {
    match report() {
      Some(value) => value
      None => { candidates: [], cutoff: 0L, days: 0, enabled: false, root: "", }
    }
  }
  let has_report = fn() { report() is Some(_) }
  let enabled = fn() { report_value().enabled }
  let busy = fn() { acting() || loading() }
  let actions : Array[DomNode] = [
    action_button(
      "retention-prune",
      delete_button_class(),
      fn() {
        if acting() {
          "Pruning…"
        } else if confirming() {
          "Confirm prune…"
        } else {
          "Prune expired data"
        }
      },
      fn() { busy() || !loaded() || !enabled() },
      fn() { app.request_retention_prune() },
      title=fn() {
        if !loaded() {
          "The retention report is not loaded yet"
        } else if !enabled() {
          "Retention is disabled (LIMES_RETENTION_DAYS=0); there is nothing the console will prune"
        } else if confirming() {
          "Click again within 3 seconds to remove expired ephemeral data"
        } else {
          "Remove expired ephemeral data (asks for confirmation)"
        }
      },
    ),
    action_button(
      "retention-refresh",
      cancel_button_class(),
      fn() { "Refresh" },
      fn() { loading() || acting() },
      fn() { app.load_retention() },
    ),
    action_button(
      "retention-close",
      cancel_button_class(),
      fn() { "Close" },
      fn() { false },
      fn() { app.show_retention.set(false) },
    ),
  ]
  let children : Array[DomNode] = [
    pane_header(
      "Retention",
      "retention-count",
      fn() { candidates().length().to_string() },
      actions,
    ),
    p(id="retention-hint", class=registry_hint_class()) <| [
      text(
        "Retention sweeps only expired ephemeral data under the console's ephemeral root; session records, human files and sources are never removed. Prune removes the entries listed below and asks for a second click before it runs. It is a token-holder action.",
      ),
    ],
    error_hint("retention-error", error),
    state_hint(
      "retention-loading",
      fn() { error() == "" && !has_report() && (loading() || !loaded()) },
      fn() { "Loading retention report…" },
    ),
    show(has_report, fn() {
      fragment([
        div(class=registry_facts_class()) <| [
          span(id="retention-days", class=registry_fact_class()) <| [
            reactive_text(fn() { retention_report_days_text(report_value()) }),
          ],
          span(id="retention-enabled", class=registry_fact_class()) <| [
            reactive_text(fn() {
              let value = report_value()
              retention_enabled_text(value.enabled)
            }),
          ],
          span(id="retention-cutoff", class=registry_fact_class()) <| [
            reactive_text(fn() { retention_report_cutoff_text(report_value()) }),
          ],
          span(id="retention-root", class=registry_fact_class()) <| [
            reactive_text(fn() {
              let value = report_value()
              retention_root_text(value.root)
            }),
          ],
        ],
        state_hint("retention-empty", fn() { candidates().length() == 0 }, fn() {
          "No expired ephemeral data; nothing to prune."
        }),
        registry_list(
          "retention-candidates",
          fn() { candidates().length() > 0 },
          candidates,
          fn(candidate, index) { retention_candidate_card(index, candidate) },
        ),
      ])
    }),
    show(fn() { result() is Some(_) }, fn() {
      div(id="retention-result", class=registry_facts_class()) <| [
        span(id="retention-result-summary", class=registry_fact_class()) <| [
          reactive_text(fn() {
            match result() {
              Some(value) => retention_result_summary_text(value)
              None => ""
            }
          }),
        ],
        span(id="retention-result-policy", class=registry_fact_class()) <| [
          reactive_text(fn() {
            match result() {
              Some(value) => retention_result_policy_text(value)
              None => ""
            }
          }),
        ],
        span(id="retention-removed", class=registry_fact_class()) <| [
          reactive_text(fn() {
            match result() {
              Some(value) => retention_removed_text(value)
              None => ""
            }
          }),
        ],
        span(id="retention-errors", class=registry_fact_class()) <| [
          reactive_text(fn() {
            match result() {
              Some(value) => retention_errors_text(value)
              None => ""
            }
          }),
        ],
      ]
    }),
  ]
  pane_frame("retention-view", registry_view_class("retention-view"), children)
}
