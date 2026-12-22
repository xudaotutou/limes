///|
/// White-box tests for the Luna CSS **Style API** definitions in `styles.mbt`: the generated
/// stylesheet is deterministic, non-empty and independent of the legacy global registries;
/// every helper keeps its marker classes and appends only generated atomic classes that the
/// stylesheet actually carries; and the view's layout, status, interactive and responsive rules
/// are all present.
///
/// White-box because `luna_css`, the `@css.Style` values and the class helpers are package
/// private. No DOM or `@js` is touched, so the suite runs offline; the DOM wiring (marker +
/// atomic classes on real elements, one `#luna-css` across repaints) is covered by
/// `ui/test/wire.test.mjs`.

///|
/// Split a class attribute into its non-empty tokens.
fn wb_class_tokens(class_name : String) -> Array[String] {
  let out : Array[String] = []
  for token in class_name.split(" ").to_array() {
    let token = token.to_owned()
    if token != "" {
      out.push(token)
    }
  }
  out
}

///|
/// Whether the generated stylesheet has a rule for an atomic class: a base rule (`.cls{`) or a
/// pseudo/state rule (`.cls:` / `.cls::`).
fn wb_sheet_has_class(css : String, class_name : String) -> Bool {
  css.contains("." + class_name + "{") || css.contains("." + class_name + ":")
}

///|
/// One helper's class string is valid when the marker classes are present, in order and first;
/// every remaining token is a generated atomic class with a rule in the sheet; and there are no
/// empty tokens, duplicates or `[object Object]` artefacts.
fn wb_check_helper(
  class_name : String,
  markers : Array[String],
  css : String,
) -> Bool {
  if class_name == "" || class_name.contains("[object") {
    return false
  }
  let tokens = wb_class_tokens(class_name)
  if markers.length() > 0 {
    let prefix = markers.join(" ")
    if !class_name.has_prefix(prefix + " ") {
      return false
    }
    for marker in markers {
      if !tokens.contains(marker) {
        return false
      }
    }
  }
  let seen : Array[String] = []
  for token in tokens {
    if seen.contains(token) {
      return false
    }
    seen.push(token)
    if !markers.contains(token) && !wb_sheet_has_class(css, token) {
      return false
    }
  }
  true
}

///|
/// The needles that are missing from `css`, joined for a readable assertion failure.
fn wb_missing(css : String, needles : Array[String]) -> String {
  let out : Array[String] = []
  for needle in needles {
    if !css.contains(needle) {
      out.push(needle)
    }
  }
  out.join(", ")
}

///|
test "luna_css: deterministic, non-empty and composed only from the Style API" {
  let first = luna_css()
  assert_true(first.length() > 0)
  assert_eq(luna_css(), first)
  assert_eq(luna_css(), first)
  // The sheet is the pure `stylesheet` of the declared styles: no request-global registry is
  // read or mutated, so resolving helpers in between changes nothing.
  assert_eq(@css.stylesheet(luna_styles()), first)
  let _ = proposal_grant_class()
  let _ = proposal_card_class("pending")
  assert_eq(luna_css(), first)
  // No legacy generation artefacts, and no marker-class selectors: every rule is atomic.
  assert_false(first.contains("[object"))
  assert_false(first.contains("undefined"))
  assert_false(first.contains(".proposal-"))
  assert_false(first.contains(".files-"))
  assert_false(first.contains(".project-"))
}

///|
test "luna_css: layout, card, status, interactive and responsive rules are present" {
  let css = luna_css()
  let missing = wb_missing(css, [
    // view / list / card / facts layout
    "flex:1", "min-height:0", "overflow:auto", "scrollbar-gutter:stable", "flex-direction:column",
    "gap:10px", "padding:12px 14px", "background:var(--panel)", "border:1px solid var(--border)",
    "border-left:3px solid var(--border-strong)", "border-radius:10px", "align-items:center",
    "flex-wrap:wrap", "overflow-wrap:anywhere", "min-width:0",
    // card left-border variants (pending / active / rejected / revoked)
     "border-left-color:var(--warn)", "border-left-color:var(--ok)", "border-left-color:var(--danger)",
    "border-left-color:var(--muted)",
    // status badge colours and variants
     "color:var(--warn)", "color:var(--ok)", "color:var(--danger)", "background:var(--ok-bg)",
    "background:var(--danger-bg)", "border-color:#1f3d2a", "border-color:var(--danger-border)",
    "text-transform:lowercase",
    // typography / permissions
     "font-family:var(--mono)", "font-weight:650", "font-weight:600", "white-space:pre-wrap",
    "line-height:1.45", "text-transform:uppercase", "letter-spacing:.05em",
    // interactive states
     ":hover{", ":focus-visible{", ":disabled{", "::placeholder{", "opacity:.5",
    "opacity:.42", "cursor:default", "background:#21446f", "border-color:#3d6da9",
    "border-color:var(--accent)", "color:var(--faint)",
    // responsive rules
     "@media(max-width:900px){", "flex:1 1 100%", "max-width:none", "@media(max-width:520px){",
    "padding:10px 11px", "padding:7px 10px",
  ])
  assert_eq(missing, "")
}

///|
test "class helpers: marker classes preserved, generated atomic classes exist in the sheet" {
  let css = luna_css()
  // View / list / static-children helpers.
  assert_true(wb_check_helper(proposal_view_class(), ["proposals-view"], css))
  assert_true(wb_check_helper(proposal_list_class(), ["proposal-list"], css))
  assert_true(wb_check_helper(proposal_hint_class(), ["hint"], css))
  assert_true(wb_check_helper(proposal_notice_class(), ["notice"], css))
  // Heading and card field helpers.
  assert_true(wb_check_helper(proposal_head_class(), ["proposal-head"], css))
  assert_true(wb_check_helper(proposal_name_class(), ["proposal-name"], css))
  assert_true(
    wb_check_helper(proposal_version_class(), ["proposal-version"], css),
  )
  assert_true(
    wb_check_helper(proposal_description_class(), ["proposal-description"], css),
  )
  assert_true(wb_check_helper(proposal_facts_class(), ["proposal-facts"], css))
  assert_true(wb_check_helper(proposal_fact_class(), ["proposal-fact"], css))
  assert_true(
    wb_check_helper(
      proposal_permissions_line_class(),
      ["proposal-fact", "proposal-permissions-line"],
      css,
    ),
  )
  assert_true(
    wb_check_helper(proposal_permissions_class(), ["proposal-permissions"], css),
  )
  // Scope row and reject reason.
  assert_true(
    wb_check_helper(proposal_scope_row_class(), ["proposal-scope-row"], css),
  )
  assert_true(wb_check_helper(proposal_label_class(), ["proposal-label"], css))
  assert_true(wb_check_helper(proposal_scope_class(), ["proposal-scope"], css))
  assert_true(
    wb_check_helper(proposal_reason_class(), ["proposal-reason"], css),
  )
  assert_true(
    wb_check_helper(proposal_actions_class(), ["proposal-actions"], css),
  )
  // Action buttons keep the shared static base classes plus the proposal markers.
  assert_true(
    wb_check_helper(proposal_grant_class(), ["create", "proposal-grant"], css),
  )
  assert_true(
    wb_check_helper(proposal_reject_class(), ["delete", "proposal-reject"], css),
  )
  assert_true(
    wb_check_helper(proposal_revoke_class(), ["delete", "proposal-revoke"], css),
  )
  // Dynamic card / status / served variants: each marker keeps the API status word and the
  // matching colour variant is chosen by `.when(...)`.
  for status in ["pending", "active", "rejected", "revoked"] {
    assert_true(
      wb_check_helper(
        proposal_card_class(status),
        ["proposal-card", "proposal-card-" + status],
        css,
      ),
    )
    assert_true(
      wb_check_helper(
        proposal_status_class(status),
        ["proposal-status", "proposal-status-" + status],
        css,
      ),
    )
  }
  // An unknown status keeps the markers and only the base rules.
  assert_true(
    wb_check_helper(
      proposal_card_class("unknown"),
      ["proposal-card", "proposal-card-unknown"],
      css,
    ),
  )
  assert_true(
    wb_check_helper(
      proposal_status_class("unknown"),
      ["proposal-status", "proposal-status-unknown"],
      css,
    ),
  )
  assert_true(
    wb_check_helper(
      proposal_served_class(true),
      ["proposal-served", "proposal-served-ok"],
      css,
    ),
  )
  assert_true(
    wb_check_helper(
      proposal_served_class(false),
      ["proposal-served", "proposal-served-warn"],
      css,
    ),
  )
}

///|
test "dynamic variants: status / served picks different atomic classes" {
  let pending = proposal_card_class("pending")
  let active = proposal_card_class("active")
  let rejected = proposal_card_class("rejected")
  let revoked = proposal_card_class("revoked")
  // Every status yields a distinct class string (its own marker + colour atom).
  let all = [pending, active, rejected, revoked]
  for i in 0..<all.length() {
    for j in (i + 1)..<all.length() {
      assert_true(all[i] != all[j])
    }
  }
  assert_true(active.has_prefix("proposal-card proposal-card-active "))
  assert_true(revoked.has_prefix("proposal-card proposal-card-revoked "))
  assert_true(
    proposal_status_class("pending") != proposal_status_class("active"),
  )
  assert_true(proposal_served_class(true) != proposal_served_class(false))
  // The others' status variants are not attached to an active card.
  assert_false(active.contains("proposal-card-pending"))
  assert_false(active.contains("proposal-card-rejected"))
  assert_false(active.contains("proposal-card-revoked"))
  // A served bool picks exactly one of the two colour variants.
  assert_true(proposal_served_class(true).contains("proposal-served-ok"))
  assert_false(proposal_served_class(true).contains("proposal-served-warn"))
  assert_true(proposal_served_class(false).contains("proposal-served-warn"))
  assert_false(proposal_served_class(false).contains("proposal-served-ok"))
}

///|
test "class helpers are pure: class names are stable across calls" {
  // Same inputs, same class strings, no registration order dependence.
  assert_eq(proposal_view_class(), proposal_view_class())
  assert_eq(proposal_card_class("active"), proposal_card_class("active"))
  assert_eq(proposal_status_class("pending"), proposal_status_class("pending"))
  assert_eq(proposal_served_class(true), proposal_served_class(true))
  assert_eq(proposal_grant_class(), proposal_grant_class())
  assert_eq(proposal_reject_class(), proposal_reject_class())
  assert_eq(proposal_revoke_class(), proposal_revoke_class())
  assert_eq(proposal_scope_class(), proposal_scope_class())
  // Resolving helpers does not mutate the sheet or reorder it.
  let before = luna_css()
  let _ = proposal_card_class("rejected")
  let _ = proposal_served_class(false)
  let _ = proposal_grant_class()
  assert_eq(luna_css(), before)
  // The class strings never contain empty tokens or object renderings.
  for
    class_name in [
      proposal_view_class(),
      proposal_hint_class(),
      proposal_notice_class(),
      proposal_card_class("pending"),
      proposal_status_class("active"),
      proposal_grant_class(),
      proposal_reject_class(),
      proposal_revoke_class(),
      proposal_served_class(true),
    ] {
    assert_false(class_name.contains("[object"))
    for token in wb_class_tokens(class_name) {
      assert_true(token.length() > 0)
    }
    assert_eq(
      class_name.split(" ").to_array().length(),
      wb_class_tokens(class_name).length(),
    )
  }
}
