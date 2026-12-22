///|
/// Luna CSS **Style API** definitions for the operator Proposals view (ADR 0033).
///
/// The `@css.Style` values below are declared once at module scope, outside every render
/// callback: they are immutable, keep no global-registry state, and hash each declaration to a
/// deterministic atomic class name, so a repaint reuses exactly the same classes. `luna_css()`
/// resolves the complete sheet with `@css.stylesheet` (including variants that are not active
/// yet); `install_luna_styles()` injects that sheet once into the page head as
/// `<style id="luna-css">`. `render_to` owns `#app` only, so the head style survives every
/// repaint and is never injected again.
///
/// The helpers return the marker class(es) the DOM, tests and shared static rules depend on
/// (`proposal-card proposal-card-<status>`, `proposal-head`, `create proposal-grant`, ...) and
/// append generated atomic classes. The visual declarations for the Proposals view live only
/// here; `ui/site/index.html` keeps the page shell and the shared static classes (`hint`,
/// `notice`, `create`, `delete`, `files-view`, ...).
///
/// Luna's atomic model has no descendant or compound selectors, so every rule that was written
/// as `.proposal-actions .create`, `.proposal-actions .proposal-grant` or
/// `.proposal-scope:disabled,.proposal-reason:disabled` is expressed as an atomic class placed
/// directly on the element (the `proposal_grant_style`/`proposal_reject_style`/
/// `proposal_revoke_style` extras, and the `:disabled` rules on the scope/reason styles). The
/// old `.proposals-view > .hint`/`> .notice` margins are atomic classes on those children.

// ---------------------------------------------------------------------------------------
// View, list and heading
// ---------------------------------------------------------------------------------------

///|
/// The Proposals view container: fills the right pane and scrolls like the other right-pane
/// views (the marker class `files-view` stays on the element for shared static layout too).
let proposal_view_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "1"),
  @css.rule(@css.MinHeight, "0"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.PaddingRight, "4px"),
  @css.rule(@css.ScrollbarGutter, "stable"),
])

///|
/// The direct `hint`/`notice` children of the view. Luna has no `>` combinator, so the old
/// `.proposals-view > .hint` / `> .notice` margin is carried by an atomic class on those rows.
let proposal_view_child_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "14px 0"),
])

///|
/// The card list (`#proposals`).
let proposal_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "10px"),
  @css.rule(@css.Margin, "0 0 14px"),
])

///|
/// One card's head row: name, version and status badge.
let proposal_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.MarginBottom, "6px"),
  @css.rule_media("max-width:520px", @css.Gap, "6px"),
])

///|
/// The proposal name on a card.
let proposal_name_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "13.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// The `v<version>` label on a card.
let proposal_version_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
])

// ---------------------------------------------------------------------------------------
// Card and left-border status variants
// ---------------------------------------------------------------------------------------

///|
/// Card base: panel surface, border, left status rail and the 520 px padding. The rail colour
/// is chosen by composing one of the `proposal_card_*_style` variants below.
let proposal_card_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "12px 14px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderLeft, "3px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule_media("max-width:520px", @css.Padding, "10px 11px"),
])

///|
let proposal_card_pending_style : @css.Style = @css.create([
  @css.rule(@css.BorderLeftColor, "var(--warn)"),
])

///|
let proposal_card_active_style : @css.Style = @css.create([
  @css.rule(@css.BorderLeftColor, "var(--ok)"),
])

///|
let proposal_card_rejected_style : @css.Style = @css.create([
  @css.rule(@css.BorderLeftColor, "var(--danger)"),
])

///|
let proposal_card_revoked_style : @css.Style = @css.create([
  @css.rule(@css.BorderLeftColor, "var(--muted)"),
])

// ---------------------------------------------------------------------------------------
// Status badge and its variants
// ---------------------------------------------------------------------------------------

///|
/// The status badge base (the word is text, set lowercase by CSS; the API value is the
/// `proposal-status-<status>` marker class).
let proposal_status_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule(@css.TextTransform, "lowercase"),
])

///|
let proposal_status_pending_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border-strong)"),
])

///|
let proposal_status_active_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
  @css.rule(@css.Background, "var(--ok-bg)"),
  @css.rule(@css.BorderColor, "#1f3d2a"),
])

///|
let proposal_status_rejected_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule(@css.Background, "var(--danger-bg)"),
  @css.rule(@css.BorderColor, "var(--danger-border)"),
])

///|
let proposal_status_revoked_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border-strong)"),
])

// ---------------------------------------------------------------------------------------
// Description, facts and requested permissions
// ---------------------------------------------------------------------------------------

///|
let proposal_description_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Margin, "0 0 8px"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// A row of facts (proposing session, scope, validation, times).
let proposal_facts_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px 12px"),
  @css.rule(@css.Margin, "0 0 6px"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// One fact span inside a facts row.
let proposal_fact_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// The `requested capabilities:` line: a fact paragraph with its own spacing.
let proposal_permissions_line_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0 0 6px"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// The compact permissions JSON (or "none (pure compute)") as monospace text.
let proposal_permissions_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.WhiteSpace, "pre-wrap"),
])

// ---------------------------------------------------------------------------------------
// Scope row, label, select and reject reason
// ---------------------------------------------------------------------------------------

///|
let proposal_scope_row_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MinWidth, "0"),
])

///|
let proposal_label_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.TextTransform, "uppercase"),
  @css.rule(@css.LetterSpacing, ".05em"),
  @css.rule(@css.Flex, "none"),
])

///|
/// Grant-scope `<select>`. Hover/focus-visible nudge the border to the accent; the disabled
/// state dims it while an action or list reload is in flight.
let proposal_scope_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "4px 8px"),
  @css.rule(@css.BorderRadius, "7px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.MaxWidth, "100%"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--accent)"),
  @css.rule_on(@css.FocusVisible, @css.BorderColor, "var(--accent)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".5"),
])

///|
/// Optional reject-reason input. At `max-width:900px` it takes the full row width instead of
/// its 170–320 px basis.
let proposal_reason_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "1 1 170px"),
  @css.rule(@css.MinWidth, "140px"),
  @css.rule(@css.MaxWidth, "320px"),
  @css.rule(@css.Padding, "6px 9px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule_on(@css.Placeholder, @css.Color, "var(--faint)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--accent)"),
  @css.rule_on(@css.FocusVisible, @css.BorderColor, "var(--accent)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".5"),
  @css.rule_media("max-width:900px", @css.Flex, "1 1 100%"),
  @css.rule_media("max-width:900px", @css.MaxWidth, "none"),
])

// ---------------------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------------------

///|
/// The action row: the reject reason and the Grant capabilities / Reject / Revoke buttons.
let proposal_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginTop, "8px"),
])

///|
/// Bits shared by every Proposals action button: never shrink or wrap, and dim while disabled.
/// The button still carries the shared static `create`/`delete` classes for its base look.
let proposal_action_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `Grant capabilities` extras: tighter padding and the same hover/disabled look as the shared
/// `.create` button (the atomic sheet is injected after page CSS, so the hover is restated here
/// with the identical values to keep `.create:hover` working logically).
let proposal_grant_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "7px 12px"),
  @css.rule_on(@css.Hover, @css.Background, "#21446f"),
  @css.rule_on(@css.Hover, @css.BorderColor, "#3d6da9"),
  @css.rule_media("max-width:520px", @css.Padding, "7px 10px"),
])

///|
/// `Reject` extras: tighter padding and the same hover look as the shared `.delete` button
/// (`.delete:hover` in `index.html` still applies logically; the atomic hover restates it so
/// the injected sheet's order does not change the colour).
let proposal_reject_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "7px 11px"),
  @css.rule_on(@css.Hover, @css.Background, "var(--danger-bg)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--danger-border)"),
  @css.rule_on(@css.Hover, @css.Color, "var(--danger)"),
  @css.rule_media("max-width:520px", @css.Padding, "7px 10px"),
])

///|
/// `Revoke` extras: the same danger-button hover and responsive padding as `Reject`.
let proposal_revoke_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "7px 11px"),
  @css.rule_on(@css.Hover, @css.Background, "var(--danger-bg)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--danger-border)"),
  @css.rule_on(@css.Hover, @css.Color, "var(--danger)"),
  @css.rule_media("max-width:520px", @css.Padding, "7px 10px"),
])

// ---------------------------------------------------------------------------------------
// Served fact
// ---------------------------------------------------------------------------------------

///|
/// The active card's Served / Not served line.
let proposal_served_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "8px 0 0"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
let proposal_served_ok_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
])

///|
let proposal_served_warn_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
])

// ---------------------------------------------------------------------------------------
// Stylesheet and injection
// ---------------------------------------------------------------------------------------

///|
/// Every Proposals style, including variants that are not currently active: `@css.stylesheet`
/// must see all of them so a status change or a reload never needs a second injection.
fn luna_styles() -> Array[@css.Style] {
  [
    proposal_view_style, proposal_view_child_style, proposal_list_style, proposal_head_style,
    proposal_name_style, proposal_version_style, proposal_card_style, proposal_card_pending_style,
    proposal_card_active_style, proposal_card_rejected_style, proposal_card_revoked_style,
    proposal_status_style, proposal_status_pending_style, proposal_status_active_style,
    proposal_status_rejected_style, proposal_status_revoked_style, proposal_description_style,
    proposal_facts_style, proposal_fact_style, proposal_permissions_line_style, proposal_permissions_style,
    proposal_scope_row_style, proposal_label_style, proposal_scope_style, proposal_reason_style,
    proposal_actions_style, proposal_action_style, proposal_grant_style, proposal_reject_style,
    proposal_revoke_style, proposal_served_style, proposal_served_ok_style, proposal_served_warn_style,
  ]
}

///|
/// The generated atomic stylesheet for the Proposals view. Deterministic and independent of
/// the legacy global CSS registries; calling it never mutates any state.
fn luna_css() -> String {
  @css.stylesheet(luna_styles())
}

///|
/// Inject the generated Luna stylesheet into the page head once, as `<style id="luna-css">`.
/// `render_to` owns `#app` only, so this runs at start-up and the head style survives every
/// repaint; a second call is a no-op.
fn install_luna_styles() -> Unit {
  let doc = @doc.document()
  match doc.getElementById("luna-css") {
    Some(_) => ()
    None =>
      match doc.head() {
        Some(head) => {
          let style = doc.createElement("style")
          style.as_any()._set("id", @js.any("luna-css"))
          style.as_any()._set("textContent", @js.any(luna_css()))
          head.as_any()._call("appendChild", [style.as_any()]) |> ignore
        }
        None => ()
      }
  }
}

// ---------------------------------------------------------------------------------------
// Class helpers: existing marker classes first, then generated atomic classes.
// ---------------------------------------------------------------------------------------

///|
/// Marker classes stay in the DOM for tests/debug and shared static rules; the atomic classes
/// are appended after them.
fn proposal_class(markers : String, styles : Array[@css.Style]) -> String {
  markers + " " + @css.attrs(styles).class_name
}

///|
fn proposal_view_class() -> String {
  proposal_class("proposals-view", [proposal_view_style])
}

///|
fn proposal_view_child_class(markers : String) -> String {
  proposal_class(markers, [proposal_view_child_style])
}

///|
fn proposal_hint_class() -> String {
  proposal_view_child_class("hint")
}

///|
fn proposal_notice_class() -> String {
  proposal_view_child_class("notice")
}

///|
fn proposal_list_class() -> String {
  proposal_class("proposal-list", [proposal_list_style])
}

///|
fn proposal_head_class() -> String {
  proposal_class("proposal-head", [proposal_head_style])
}

///|
fn proposal_name_class() -> String {
  proposal_class("proposal-name", [proposal_name_style])
}

///|
fn proposal_version_class() -> String {
  proposal_class("proposal-version", [proposal_version_style])
}

///|
/// A card's marker classes are `proposal-card proposal-card-<status>`; the left-border colour
/// is the matching status variant.
fn proposal_card_class(status : String) -> String {
  proposal_class("proposal-card proposal-card-" + status, [
    proposal_card_style,
    proposal_card_pending_style.when(status == "pending"),
    proposal_card_active_style.when(status == "active"),
    proposal_card_rejected_style.when(status == "rejected"),
    proposal_card_revoked_style.when(status == "revoked"),
  ])
}

///|
/// A status badge's marker classes are `proposal-status proposal-status-<status>`; the badge
/// colours follow the same status variant.
fn proposal_status_class(status : String) -> String {
  proposal_class("proposal-status proposal-status-" + status, [
    proposal_status_style,
    proposal_status_pending_style.when(status == "pending"),
    proposal_status_active_style.when(status == "active"),
    proposal_status_rejected_style.when(status == "rejected"),
    proposal_status_revoked_style.when(status == "revoked"),
  ])
}

///|
fn proposal_description_class() -> String {
  proposal_class("proposal-description", [proposal_description_style])
}

///|
fn proposal_facts_class() -> String {
  proposal_class("proposal-facts", [proposal_facts_style])
}

///|
fn proposal_fact_class() -> String {
  proposal_class("proposal-fact", [proposal_fact_style])
}

///|
fn proposal_permissions_line_class() -> String {
  proposal_class("proposal-fact proposal-permissions-line", [
    proposal_fact_style, proposal_permissions_line_style,
  ])
}

///|
fn proposal_permissions_class() -> String {
  proposal_class("proposal-permissions", [proposal_permissions_style])
}

///|
fn proposal_scope_row_class() -> String {
  proposal_class("proposal-scope-row", [proposal_scope_row_style])
}

///|
fn proposal_label_class() -> String {
  proposal_class("proposal-label", [proposal_label_style])
}

///|
fn proposal_scope_class() -> String {
  proposal_class("proposal-scope", [proposal_scope_style])
}

///|
fn proposal_reason_class() -> String {
  proposal_class("proposal-reason", [proposal_reason_style])
}

///|
fn proposal_actions_class() -> String {
  proposal_class("proposal-actions", [proposal_actions_style])
}

///|
fn proposal_grant_class() -> String {
  proposal_class("create proposal-grant", [
    proposal_action_style, proposal_grant_style,
  ])
}

///|
fn proposal_reject_class() -> String {
  proposal_class("delete proposal-reject", [
    proposal_action_style, proposal_reject_style,
  ])
}

///|
fn proposal_revoke_class() -> String {
  proposal_class("delete proposal-revoke", [
    proposal_action_style, proposal_revoke_style,
  ])
}

///|
/// `proposal-served proposal-served-ok` or `proposal-served proposal-served-warn`.
fn proposal_served_class(served : Bool) -> String {
  let markers = if served {
    "proposal-served proposal-served-ok"
  } else {
    "proposal-served proposal-served-warn"
  }
  proposal_class(markers, [
    proposal_served_style,
    proposal_served_ok_style.when(served),
    proposal_served_warn_style.when(!served),
  ])
}
