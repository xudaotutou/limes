///|
/// Luna CSS **Style API** definitions: the shared primitives, the person Proposals view
/// (ADR 0033), and the single generated stylesheet for every view in the console.
///
/// The `@css.Style` values in this package (`styles.mbt`, `shell_styles.mbt`,
/// `files_styles.mbt`, `bridge_styles.mbt`, `registries_styles.mbt`) are declared once at module scope, outside every render callback: they
/// are immutable, keep no global-registry state, and hash each declaration to a deterministic
/// atomic class name, so an update reuses exactly the same classes. `luna_css()` resolves the
/// complete sheet with `@css.stylesheet` (including variants that are not active yet);
/// `install_luna_styles()` injects that sheet once into the page head as `<style id="luna-css">`.
/// `#app` is mounted once and only subtrees switch, so the head style survives every update
/// and is never injected again.
///
/// The helpers return the marker class(es) the DOM and tests depend on (`session selected`,
/// `status status-running`, `proposal-card proposal-card-<status>`, `create proposal-grant`,
/// ...) and append generated atomic classes. `ui/site/index.html` keeps only the page base
/// layer (`:root` design tokens, the element reset, `#app` and the generic `:focus-visible` /
/// `::selection` rules); every view rule lives here and is injected after that base so its
/// atoms win ties.
///
/// Luna's atomic model has no descendant, compound-class, attribute or element selectors, so
/// every such rule from the old static stylesheet is expressed as an atomic class placed
/// directly on the element: `.session.selected` is `.when(selected)`, `.tools-toggle
/// [aria-pressed="true"]` is `.when(pressed)`, `.failure .hint` is an extra margin atom on the
/// hint, `.tree-dir .file-name` is an extra colour/monospace atom on the name, and the
/// two-step `.delete.armed` is a `.when(armed)` variant. Pseudo-classes and pseudo-elements
/// (hover, focus-visible, disabled, placeholder, empty, last-child, `:hover:not(:disabled)`)
/// and media queries stay in the Style API via `rule_on`, `rule_when` and `rule_media`.

// ---------------------------------------------------------------------------------------
// Shared primitives: page-wide components used by more than one view (hint, notice, count,
// heading, buttons), plus the one `luna_class` helper every view style module builds on.
// All `@css.Style` values are top-level immutable declarations; helpers combine them, keeping
// the existing marker classes first and appending the generated atomic classes.
// ---------------------------------------------------------------------------------------

///|
/// The one class-string builder: existing marker classes first (in their original order), then
/// the generated atomic classes. Empty marker sets are allowed for elements that had no class
/// before migration (for example the `#timeline` list or the pane `<h2>`s); an empty atom set
/// leaves the markers untouched instead of adding a trailing space.
fn luna_class(markers : String, styles : Array[@css.Style]) -> String {
  let atoms = @css.attrs(styles).class_name
  if markers == "" {
    atoms
  } else if atoms == "" {
    markers
  } else {
    markers + " " + atoms
  }
}

///|
/// `.hint`: the muted small helper line used across views. Contextual margins are separate
/// style values composed on top of this one (`.pane > .hint`, `.failure .hint`, ...).
let hint_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontSize, "12px"),
])

///|
/// The `margin: 14px 0` of a direct hint child of a right-pane view (old `.pane > .hint`,
/// `.tools-view > .hint`, `.proposals-view > .hint`): a descendant selector, so it is carried
/// as an atomic class on the hint itself.
let view_hint_margin_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "14px 0"),
])

///|
/// `.notice`: the inline action result / error line. Empty notices hide themselves. The
/// success colour is a `.when(ok)` variant; per-view margins are composed separately.
let notice_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule_on(@css.Empty, @css.Display, "none"),
])

///|
let notice_ok_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
])

///|
/// `.count`: the small rounded count badge beside a view heading or in the session list.
let count_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.Padding, "0 7px"),
  @css.rule(@css.BorderRadius, "999px"),
])

///|
/// `.session-ref`: the monospace session id under a detail title or in a Files header.
let session_ref_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "4px 0 0"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.meta`: the small fact line (state, turns, spend) above the details.
let meta_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Margin, "0 0 8px"),
])

///|
/// The right-pane scrolling container shared by `.pane`, `.files-view`, `.projects-view`,
/// `.proposals-view` and `.tools-view` (old `#files`-era views all repeated these declarations).
let scroll_pane_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "1"),
  @css.rule(@css.MinHeight, "0"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.PaddingRight, "4px"),
  @css.rule(@css.ScrollbarGutter, "stable"),
])

///|
/// The 20 px pane heading shared by `.detail-head h2`, `.tools-head h2`, `.files-head h2` and
/// the Proposals heading (the detail title adds its own wrap and 900 px size on top).
let pane_head_title_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.FontSize, "20px"),
  @css.rule(@css.LineHeight, "1.3"),
  @css.rule(@css.FontWeight, "650"),
])

///|
/// The old `.create, .connect` button. Building the rules through a function lets the Proposals
/// Grant button reuse the identical base and hover declarations with its tighter padding without
/// composing a hover-only style over a style that also declares the base value (Luna composes
/// a property group as a whole, so a hover-only override would drop the base declaration).
fn create_button_rules(
  padding : String,
  media_padding : String?,
) -> Array[@css.StyleRule] {
  let rules : Array[@css.StyleRule] = [
    @css.rule(@css.Padding, padding),
    @css.rule(@css.BorderRadius, "8px"),
    @css.rule(@css.Background, "#1b3557"),
    @css.rule(@css.Border, "1px solid #30598e"),
    @css.rule(@css.Color, "#d6e7ff"),
    @css.rule(@css.FontSize, "12.5px"),
    @css.rule(@css.FontWeight, "600"),
    @css.rule_on(@css.Hover, @css.Background, "#21446f"),
    @css.rule_on(@css.Hover, @css.BorderColor, "#3d6da9"),
    @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
    @css.rule_on(@css.Disabled, @css.Cursor, "default"),
  ]
  match media_padding {
    Some(value) =>
      rules.push(@css.rule_media("max-width:520px", @css.Padding, value))
    None => ()
  }
  rules
}

///|
/// `.create` / `.connect`.
let create_button_style : @css.Style = @css.create(
  create_button_rules("8px 13px", None),
)

///|
/// `.cancel`: the neutral button used by every view header's Refresh/Close and the New form.
let cancel_button_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "8px 12px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-3)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// The old `.delete` button, shared by the detail's Stop session, a project's Delete and the
/// Proposals Reject/Revoke (which add their own 520 px padding through this rule builder).
fn delete_button_rules(media_padding : String?) -> Array[@css.StyleRule] {
  let rules : Array[@css.StyleRule] = [
    @css.rule(@css.Padding, "7px 11px"),
    @css.rule(@css.BorderRadius, "8px"),
    @css.rule(@css.Background, "transparent"),
    @css.rule(@css.Border, "1px solid var(--border-strong)"),
    @css.rule(@css.Color, "var(--text-soft)"),
    @css.rule(@css.FontSize, "12px"),
    @css.rule_on(@css.Hover, @css.Background, "var(--danger-bg)"),
    @css.rule_on(@css.Hover, @css.BorderColor, "var(--danger-border)"),
    @css.rule_on(@css.Hover, @css.Color, "var(--danger)"),
    @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
    @css.rule_on(@css.Disabled, @css.Cursor, "default"),
  ]
  match media_padding {
    Some(value) =>
      rules.push(@css.rule_media("max-width:520px", @css.Padding, value))
    None => ()
  }
  rules
}

///|
let delete_button_style : @css.Style = @css.create(delete_button_rules(None))

///|
/// `.delete.armed`: the two-step confirmation colour; composed over `.delete` with `.when`.
/// It replaces the whole background/border-color/color groups, so the danger hover is off while
/// armed, matching the old later `.delete.armed` rule.
let delete_armed_style : @css.Style = @css.create([
  @css.rule(@css.Background, "#5a2530"),
  @css.rule(@css.BorderColor, "#a04451"),
  @css.rule(@css.Color, "#fff"),
])

///|
/// `.send`: the composer's primary action.
let send_button_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "9px 15px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule(@css.Border, "1px solid transparent"),
  @css.rule(@css.Background, "#1b3557"),
  @css.rule(@css.BorderColor, "#30598e"),
  @css.rule(@css.Color, "#d6e7ff"),
  @css.rule_on(@css.Hover, @css.Background, "#21446f"),
  @css.rule_on(@css.Hover, @css.BorderColor, "#3d6da9"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `.stop`: the composer's Stop command and the error screen's "Use a different token".
let stop_button_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "9px 15px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule(@css.Border, "1px solid transparent"),
  @css.rule(@css.Background, "var(--danger-bg)"),
  @css.rule(@css.BorderColor, "var(--danger-border)"),
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule_on(@css.Hover, @css.Background, "#371b20"),
  @css.rule_on(@css.Hover, @css.BorderColor, "#733342"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `.download`: the compact secondary action (Download, Preview, Use for new session, ...).
let download_button_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.Padding, "4px 9px"),
  @css.rule(@css.BorderRadius, "7px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-3)"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".4"),
])

// ---------------------------------------------------------------------------------------
// Shared class helpers (markers first, atoms appended)
// ---------------------------------------------------------------------------------------

///|
fn hint_class() -> String {
  luna_class("hint", [hint_style])
}

///|
/// A direct hint child of the right-pane view container (`.pane > .hint`, `.tools-view > .hint`,
/// `.proposals-view > .hint`): the old `margin: 14px 0` is an atom on the hint.
fn view_hint_class() -> String {
  luna_class("hint", [hint_style, view_hint_margin_style])
}

///|
fn notice_class(ok : Bool) -> String {
  let markers = if ok { "notice ok" } else { "notice" }
  luna_class(markers, [notice_style, notice_ok_style.when(ok)])
}

///|
fn count_class() -> String {
  luna_class("count", [count_style])
}

///|
fn session_ref_class() -> String {
  luna_class("session-ref", [session_ref_style])
}

///|
fn meta_class() -> String {
  luna_class("meta", [meta_style])
}

///|
fn pane_head_title_class() -> String {
  luna_class("", [pane_head_title_style])
}

///|
fn create_button_class() -> String {
  luna_class("create", [create_button_style])
}

///|
fn connect_button_class() -> String {
  luna_class("connect", [create_button_style])
}

///|
fn cancel_button_class() -> String {
  luna_class("cancel", [cancel_button_style])
}

///|
fn delete_button_class() -> String {
  luna_class("delete", [delete_button_style])
}

///|
fn send_button_class() -> String {
  luna_class("send", [send_button_style])
}

///|
fn stop_button_class() -> String {
  luna_class("stop", [stop_button_style])
}

///|
fn download_button_class() -> String {
  luna_class("download", [download_button_style])
}

// ---------------------------------------------------------------------------------------
// View, list and heading
// ---------------------------------------------------------------------------------------

///|
/// The Proposals view container: fills the right pane and scrolls like the other right-pane
/// views (the marker classes `files-view proposals-view` stay on the element alongside the
/// generated scroll atoms).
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
/// The button also keeps its `create`/`delete` markers and the shared base/hover atoms from the
/// matching rule builder (`proposal_grant_style` / `proposal_reject_style`).
let proposal_action_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `Grant capabilities`: the shared `.create` button (base, hover, disabled) with the tighter
/// Proposals padding and its 520 px padding override. Built from the shared rule list so the
/// base background/border survive alongside the hover atoms.
let proposal_grant_style : @css.Style = @css.create(
  create_button_rules("7px 12px", Some("7px 10px")),
)

///|
/// `Reject`: the shared `.delete` button (base, hover, disabled) with the 520 px padding.
let proposal_reject_style : @css.Style = @css.create(
  delete_button_rules(Some("7px 10px")),
)

///|
/// `Revoke`: the same danger-button rules as `Reject`.
let proposal_revoke_style : @css.Style = @css.create(
  delete_button_rules(Some("7px 10px")),
)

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
/// Every shared style, including variants that are not currently active: `@css.stylesheet`
/// must see all of them so a state change or a reload never needs a second injection.
fn shared_styles() -> Array[@css.Style] {
  [
    hint_style, view_hint_margin_style, notice_style, notice_ok_style, count_style,
    session_ref_style, meta_style, scroll_pane_style, pane_head_title_style, create_button_style,
    cancel_button_style, delete_button_style, delete_armed_style, send_button_style,
    stop_button_style, download_button_style,
  ]
}

///|
/// Every Proposals style, including variants that are not currently active.
fn proposal_styles() -> Array[@css.Style] {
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
/// Every style in the package: shared primitives, the Proposals view, the shell/auth/sidebar/
/// detail/timeline/say/tools views and the Files/Projects/human/git views.
fn luna_styles() -> Array[@css.Style] {
  let styles : Array[@css.Style] = []
  for style in shared_styles() {
    styles.push(style)
  }
  for style in proposal_styles() {
    styles.push(style)
  }
  for style in shell_styles() {
    styles.push(style)
  }
  for style in files_styles() {
    styles.push(style)
  }
  for style in bridge_styles() {
    styles.push(style)
  }
  for style in registries_styles() {
    styles.push(style)
  }
  styles
}

///|
/// The generated atomic stylesheet for the Proposals view. Deterministic and independent of
/// the legacy global CSS registries; calling it never mutates any state.
fn luna_css() -> String {
  @css.stylesheet(luna_styles())
}

///|
/// Inject the generated Luna stylesheet into the page head once, as `<style id="luna-css">`.
/// `#app` is mounted once, so this runs at start-up and the head style survives every
/// update; a second call is a no-op.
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
fn proposal_view_class() -> String {
  luna_class("proposals-view", [proposal_view_style])
}

///|
/// A direct hint child of the Proposals view: the old `.proposals-view > .hint` margin is an atom
/// on the hint, on top of the shared hint look.
fn proposal_hint_class() -> String {
  luna_class("hint", [hint_style, proposal_view_child_style])
}

///|
/// A direct error notice of the Proposals view: the old `.proposals-view > .notice` margin is an
/// atom on the notice, on top of the shared notice look (including `:empty{display:none}`).
fn proposal_notice_class() -> String {
  luna_class("notice", [notice_style, proposal_view_child_style])
}

///|
fn proposal_list_class() -> String {
  luna_class("proposal-list", [proposal_list_style])
}

///|
fn proposal_head_class() -> String {
  luna_class("proposal-head", [proposal_head_style])
}

///|
fn proposal_name_class() -> String {
  luna_class("proposal-name", [proposal_name_style])
}

///|
fn proposal_version_class() -> String {
  luna_class("proposal-version", [proposal_version_style])
}

///|
/// A card's marker classes are `proposal-card proposal-card-<status>`; the left-border colour
/// is the matching status variant.
fn proposal_card_class(status : String) -> String {
  luna_class("proposal-card proposal-card-" + status, [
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
  luna_class("proposal-status proposal-status-" + status, [
    proposal_status_style,
    proposal_status_pending_style.when(status == "pending"),
    proposal_status_active_style.when(status == "active"),
    proposal_status_rejected_style.when(status == "rejected"),
    proposal_status_revoked_style.when(status == "revoked"),
  ])
}

///|
fn proposal_description_class() -> String {
  luna_class("proposal-description", [proposal_description_style])
}

///|
fn proposal_facts_class() -> String {
  luna_class("proposal-facts", [proposal_facts_style])
}

///|
fn proposal_fact_class() -> String {
  luna_class("proposal-fact", [proposal_fact_style])
}

///|
fn proposal_permissions_line_class() -> String {
  luna_class("proposal-fact proposal-permissions-line", [
    proposal_fact_style, proposal_permissions_line_style,
  ])
}

///|
fn proposal_permissions_class() -> String {
  luna_class("proposal-permissions", [proposal_permissions_style])
}

///|
fn proposal_scope_row_class() -> String {
  luna_class("proposal-scope-row", [proposal_scope_row_style])
}

///|
fn proposal_label_class() -> String {
  luna_class("proposal-label", [proposal_label_style])
}

///|
fn proposal_scope_class() -> String {
  luna_class("proposal-scope", [proposal_scope_style])
}

///|
fn proposal_reason_class() -> String {
  luna_class("proposal-reason", [proposal_reason_style])
}

///|
fn proposal_actions_class() -> String {
  luna_class("proposal-actions", [proposal_actions_style])
}

///|
fn proposal_grant_class() -> String {
  luna_class("create proposal-grant", [
    proposal_action_style, proposal_grant_style,
  ])
}

///|
fn proposal_reject_class() -> String {
  luna_class("delete proposal-reject", [
    proposal_action_style, proposal_reject_style,
  ])
}

///|
fn proposal_revoke_class() -> String {
  luna_class("delete proposal-revoke", [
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
  luna_class(markers, [
    proposal_served_style,
    proposal_served_ok_style.when(served),
    proposal_served_warn_style.when(!served),
  ])
}
