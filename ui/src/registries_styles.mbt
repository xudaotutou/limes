///|
/// Luna CSS **Style API** definitions for the person-managed registries (ADR 0035): the
/// **Providers**, **MCP**, **Skills** and **Toolhost** views, their forms, cards, badges and
/// the four sidebar toggles.
///
/// Like the other view modules, every `@css.Style` value is declared once at module scope,
/// outside every render callback; the helpers keep the marker classes the DOM and tests depend
/// on first and append generated atomic classes. `registries_styles()` is added to
/// `luna_styles()` so the one `#luna-css` sheet covers every state, including inactive
/// variants. `ui/site/index.html` stays the base/token layer only.
///
/// Shared look is reused rather than duplicated: the registry cards/forms reuse the Projects
/// card and form style values with registry markers, the header reuses the Files heading row,
/// and the buttons are the shared `.create`/`.delete`/`.download`/`.cancel` primitives.

// ---------------------------------------------------------------------------------------
// New style values (everything not already defined in styles/shell/files/bridge styles).
// ---------------------------------------------------------------------------------------

///|
/// A direct hint or notice child of a registry view (the old `.proposals-view > .hint` margin).
let registry_child_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "14px 0"),
])

///|
/// A registry card that is the current default (provider): stronger border colour. The base
/// `project_card_style` border is a shorthand; this later atom overrides its colour.
let registry_card_default_style : @css.Style = @css.create([
  @css.rule(@css.BorderColor, "#2c4f7d"),
])

///|
/// `.registry-facts`: the wrapped fact row inside a registry card (style, credential state,
/// tools count, allowlist, commit/source).
let registry_facts_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "6px 12px"),
  @css.rule(@css.MarginTop, "2px"),
])

///|
/// `.registry-fact`: one small fact line inside a registry card.
let registry_fact_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.registry-badge`: the pill badge for default/enabled/disabled/status facts.
let registry_badge_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.registry-badge-accent`: the default-provider / enabled badge.
let registry_badge_accent_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--accent-strong)"),
  @css.rule(@css.Background, "#16243a"),
  @css.rule(@css.BorderColor, "#24395a"),
])

///|
/// `.registry-badge-ok`: the running / enabled-ok badge.
let registry_badge_ok_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
  @css.rule(@css.Background, "var(--ok-bg)"),
  @css.rule(@css.BorderColor, "#1f3d2a"),
])

///|
/// `.registry-badge-danger`: the failed badge.
let registry_badge_danger_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule(@css.Background, "var(--danger-bg)"),
  @css.rule(@css.BorderColor, "var(--danger-border)"),
])

///|
/// `.registry-badge-warn`: the starting badge.
let registry_badge_warn_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.Background, "#241e12"),
  @css.rule(@css.BorderColor, "#5a4a29"),
])

///|
/// `.toolhost-detail`: the toolhost's detail sentence (a fact, shown as plain text).
let registry_detail_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "8px 0 0"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.WhiteSpace, "pre-wrap"),
])

///|
/// The toolhost action row sits below its facts.
let registry_actions_spaced_style : @css.Style = @css.create([
  @css.rule(@css.MarginTop, "12px"),
])

///|
/// Every registry style, including variants that are not currently active.
fn registries_styles() -> Array[@css.Style] {
  [
    registry_child_style, registry_card_default_style, registry_facts_style, registry_fact_style,
    registry_badge_style, registry_badge_accent_style, registry_badge_ok_style, registry_badge_danger_style,
    registry_badge_warn_style, registry_detail_style, registry_actions_spaced_style,
  ]
}

// ---------------------------------------------------------------------------------------
// Class helpers: marker classes first, generated atomic classes after.
// ---------------------------------------------------------------------------------------

///|
/// A registry sidebar toggle: the shared `tools-toggle` marker + the view's own marker
/// (`providers-toggle`, ...) + the shared toggle atoms and the pressed variant.
fn registry_toggle_class(view_marker : String, pressed : Bool) -> String {
  luna_class("tools-toggle " + view_marker, [
    tools_toggle_style,
    tools_toggle_pressed_style.when(pressed),
  ])
}

///|
/// A registry view pane: the shared `files-view` scroll-container marker + the view marker
/// (`providers-view`, `mcp-view`, `skills-view`, `toolhost-view`).
fn registry_view_class(view_marker : String) -> String {
  luna_class("files-view " + view_marker, [files_view_style])
}

///|
/// A direct hint child of a registry view.
fn registry_hint_class() -> String {
  luna_class("hint", [hint_style, registry_child_style])
}

///|
/// A direct error notice child of a registry view.
fn registry_notice_class() -> String {
  luna_class("notice", [notice_style, registry_child_style])
}

///|
fn registry_list_class() -> String {
  luna_class("registry-list", [project_list_style])
}

///|
/// A registry card; `highlighted` marks the current default provider with the stronger border.
fn registry_card_class(highlighted : Bool) -> String {
  luna_class("registry-card", [
    project_card_style,
    registry_card_default_style.when(highlighted),
  ])
}

///|
fn registry_head_class() -> String {
  luna_class("registry-head", [project_head_style])
}

///|
fn registry_name_class() -> String {
  luna_class("registry-name", [project_name_style])
}

///|
fn registry_url_class() -> String {
  luna_class("file-meta registry-url", [file_meta_style, project_url_style])
}

///|
/// A registry card's description/excerpt line (the shared project instructions look).
fn registry_description_class() -> String {
  luna_class("registry-description", [project_instructions_style])
}

///|
fn registry_facts_class() -> String {
  luna_class("registry-facts", [registry_facts_style])
}

///|
fn registry_fact_class() -> String {
  luna_class("registry-fact", [registry_fact_style])
}

///|
fn registry_detail_class() -> String {
  luna_class("toolhost-detail", [registry_detail_style])
}

///|
fn registry_actions_class() -> String {
  luna_class("registry-actions", [project_actions_style])
}

///|
/// The toolhost Start/Stop/Restart row: the shared actions row plus its top margin.
fn registry_actions_spaced_class() -> String {
  luna_class("registry-actions toolhost-actions", [
    project_actions_style, registry_actions_spaced_style,
  ])
}

///|
/// A registry badge with a tone marker (`registry-badge registry-badge-<tone>`) and the matching
/// colour variant; `muted` (or an unknown tone) keeps the base badge look.
fn registry_badge_class(tone : String) -> String {
  let markers = if tone == "" {
    "registry-badge"
  } else {
    "registry-badge registry-badge-" + tone
  }
  luna_class(markers, [
    registry_badge_style,
    registry_badge_accent_style.when(tone == "accent"),
    registry_badge_ok_style.when(tone == "ok"),
    registry_badge_danger_style.when(tone == "danger"),
    registry_badge_warn_style.when(tone == "warn"),
  ])
}

///|
fn registry_form_class() -> String {
  luna_class("registry-form", [project_form_style])
}

///|
fn registry_form_title_class() -> String {
  luna_class("registry-form-title", [project_form_title_style])
}

///|
fn registry_field_class() -> String {
  luna_class("registry-field", [project_field_style])
}

///|
/// The taller tools-JSON textarea: the shared field look plus the resize/min-height rules.
fn registry_textarea_class() -> String {
  luna_class("registry-field registry-textarea", [
    project_field_style, project_instructions_input_style,
  ])
}

///|
fn registry_form_actions_class() -> String {
  luna_class("registry-form-actions", [project_form_actions_style])
}

///|
fn registry_form_hint_class() -> String {
  luna_class("hint", [hint_style, project_form_hint_style])
}

///|
/// The checkbox row inside a registry form (the shared vertical-center flex row).
fn registry_check_row_class() -> String {
  luna_class("registry-check-row", [shell_toggle_style])
}

///|
fn registry_check_class() -> String {
  luna_class("registry-check", [allow_shell_style])
}

///|
fn registry_check_label_class() -> String {
  luna_class("registry-check-label", [shell_label_style])
}
