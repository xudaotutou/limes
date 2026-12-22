///|
/// Luna CSS **Style API** definitions for the console shell and the session views: the
/// two-column page layout, auth/loading/error screens, the sidebar (session list, New form,
/// Tools/Projects/Proposals toggles, disconnect link), the session detail (header, facts,
/// diagnostics, subtasks), the timeline, the read-only Tool artifacts view, the composer and the
/// responsive rules. Every declaration came from the old static `ui/site/index.html`; the rules
/// that were descendant/compound/attribute/element selectors there are atomic classes on the
/// elements, chosen by the helpers at the bottom of this file.
///
/// Top-level immutable `@css.Style` values only: helpers combine them; no style is built inside
/// a render callback.

// ---------------------------------------------------------------------------------------
// Page layout
// ---------------------------------------------------------------------------------------

///|
/// `.app`: the sidebar + right pane grid. Below 900 px the columns become rows.
let app_style : @css.Style = @css.create([
  @css.rule(@css.Display, "grid"),
  @css.rule(@css.GridTemplateColumns, "320px minmax(0,1fr)"),
  @css.rule(@css.Height, "100%"),
  @css.rule_media("max-width:900px", @css.GridTemplateColumns, "1fr"),
  @css.rule_media(
    "max-width:900px",
    @css.GridTemplateRows,
    "minmax(170px,38vh) minmax(0,1fr)",
  ),
])

///|
/// `.list`: the sidebar panel. Below 900 px it stacks above the detail pane.
let session_list_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.BorderRight, "1px solid var(--border)"),
  @css.rule(@css.Padding, "18px 14px"),
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "12px"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.ScrollbarGutter, "stable"),
  @css.rule_media("max-width:900px", @css.BorderRight, "0"),
  @css.rule_media(
    "max-width:900px",
    @css.BorderBottom,
    "1px solid var(--border)",
  ),
  @css.rule_media("max-width:900px", @css.Padding, "14px 12px"),
])

///|
/// `.list-head`: the Sessions heading and its count badge.
let list_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "baseline"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Padding, "0 2px"),
])

///|
/// The sidebar `Sessions` `<h1>` (old `.list h1`).
let list_title_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "15px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.LetterSpacing, ".01em"),
  @css.rule(@css.Margin, "0"),
])

///|
/// `#sessions`: the session row stack (old id selector).
let sessions_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "6px"),
])

///|
/// `.empty`: the "No sessions yet" line.
let empty_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.Padding, "10px 4px"),
  @css.rule(@css.LineHeight, "1.5"),
])

// ---------------------------------------------------------------------------------------
// Session list rows and status badges
// ---------------------------------------------------------------------------------------

///|
/// `.session`: the clickable row. Hover is part of the base style; the selected state is a
/// `.when` variant that replaces the background/border-property groups (so it wins over hover
/// exactly like the old later `.session.selected` rule).
let session_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "10px 11px"),
  @css.rule(@css.Border, "1px solid transparent"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Cursor, "pointer"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-2)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--border)"),
])

///|
/// `.session.selected`.
let session_selected_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--accent-soft)"),
  @css.rule(@css.BorderColor, "#2c4f7d"),
])

///|
let session_title_style : @css.Style = @css.create([
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.session .task`: the two-line clamped task title.
let session_task_style : @css.Style = @css.create([
  @css.rule(@css.Display, "-webkit-box"),
  @css.rule("-webkit-line-clamp", "2"),
  @css.rule("-webkit-box-orient", "vertical"),
  @css.rule(@css.Overflow, "hidden"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "13px"),
  @css.rule(@css.FontWeight, "550"),
  @css.rule(@css.LineHeight, "1.4"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  // The old generic `.task{margin:0 0 10px}` applied to this span as well (the more specific
  // `.session .task` overrode its colour and size, not the margin), so the margin is kept here.
  @css.rule(@css.Margin, "0 0 10px"),
])

///|
let session_meta_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginTop, "7px"),
])

///|
/// `.session .id`: the truncated session id. Below 900 px it gets the full row width.
let session_id_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.MaxWidth, "150px"),
  @css.rule(@css.Overflow, "hidden"),
  @css.rule(@css.TextOverflow, "ellipsis"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule_media("max-width:900px", @css.MaxWidth, "none"),
])

///|
/// `.session .turns` and `.session .cost`: the footer facts.
let session_stat_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
])

///|
/// `.session .cost:empty{display:none}`: an empty cost is hidden without leaving a gap.
let session_cost_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule_on(@css.Empty, @css.Display, "none"),
])

///|
/// `.status`: the pill-shaped session status badge.
let status_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid transparent"),
  @css.rule(@css.WhiteSpace, "nowrap"),
])

///|
let status_running_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
  @css.rule(@css.Background, "var(--ok-bg)"),
  @css.rule(@css.BorderColor, "#1f3d2a"),
])

///|
let status_done_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--accent-strong)"),
  @css.rule(@css.Background, "#16243a"),
  @css.rule(@css.BorderColor, "#24395a"),
])

///|
let status_failed_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule(@css.Background, "var(--danger-bg)"),
  @css.rule(@css.BorderColor, "var(--danger-border)"),
])

///|
let status_stopped_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border-strong)"),
])

///|
let status_unknown_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border)"),
])

// ---------------------------------------------------------------------------------------
// New session zone / form
// ---------------------------------------------------------------------------------------

///|
/// `.new-zone`: the collapsed New session button wrapper.
let new_zone_style : @css.Style = @css.create([@css.rule(@css.Display, "flex")])

///|
/// `.new`: the big New session button.
let new_button_style : @css.Style = @css.create([
  @css.rule(@css.Width, "100%"),
  @css.rule(@css.Padding, "9px 12px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--accent-soft)"),
  @css.rule(@css.Border, "1px solid #2c4f7d"),
  @css.rule(@css.Color, "#cfe3ff"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(@css.Hover, @css.Background, "#193052"),
  @css.rule_on(@css.Hover, @css.BorderColor, "#3b6399"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `.new-form`: the inline New session cards.
let new_form_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Padding, "10px"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "10px"),
])

///|
/// `.new-task`: the task textarea.
let new_task_style : @css.Style = @css.create([
  @css.rule(@css.Width, "100%"),
  @css.rule(@css.MinHeight, "78px"),
  @css.rule(@css.Resize, "vertical"),
  @css.rule(@css.Padding, "9px 10px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule_on(@css.Placeholder, @css.Color, "var(--faint)"),
])

///|
/// `.new-model`: the optional model input.
let new_model_style : @css.Style = @css.create([
  @css.rule(@css.Width, "100%"),
  @css.rule(@css.Padding, "9px 10px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule_on(@css.Placeholder, @css.Color, "var(--faint)"),
])

///|
let new_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
])

///|
/// `.form-hint`: the Ctrl/⌘+Enter hint under the New form (11 px, no margin).
let form_hint_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.FontSize, "11px"),
])

///|
/// `.link`: the "Use a different token" text button at the bottom of the sidebar.
let link_style : @css.Style = @css.create([
  @css.rule(@css.Background, "none"),
  @css.rule(@css.Border, "none"),
  @css.rule(@css.Color, "var(--faint)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Padding, "0"),
  @css.rule(@css.TextAlign, "left"),
  @css.rule(@css.MarginTop, "auto"),
  @css.rule(@css.AlignSelf, "flex-start"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text-soft)"),
  @css.rule_on(@css.Hover, @css.TextDecoration, "underline"),
])

///|
/// `.tools-toggle`: the Tools/Projects/Proposals sidebar toggles. The old
/// `.tools-toggle[aria-pressed="true"]` attribute selector is the `.when(pressed)` variant; the
/// `aria-pressed` attribute stays on the element for accessibility and tests.
let tools_toggle_style : @css.Style = @css.create([
  @css.rule(@css.Width, "100%"),
  @css.rule(@css.Padding, "9px 12px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-3)"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
])

///|
/// `.tools-toggle[aria-pressed="true"]`: the pressed toggle; replaces the hover groups so the
/// pressed look does not flicker on hover (as the old later attribute rule did).
let tools_toggle_pressed_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--accent-soft)"),
  @css.rule(@css.BorderColor, "#2c4f7d"),
  @css.rule(@css.Color, "#cfe3ff"),
])

// ---------------------------------------------------------------------------------------
// Auth / loading / error screens
// ---------------------------------------------------------------------------------------

///|
/// `.auth`: the centered token/loading/error card. Below 520 px it loses its auto margins.
let auth_style : @css.Style = @css.create([
  @css.rule(@css.MaxWidth, "560px"),
  @css.rule(@css.Margin, "10vh auto 0"),
  @css.rule(@css.Padding, "26px 28px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "14px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.BoxShadow, "0 12px 40px rgba(0,0,0,.28)"),
  @css.rule_media("max-width:520px", @css.Margin, "7vh 12px 0"),
  @css.rule_media("max-width:520px", @css.Padding, "20px"),
])

///|
/// `.auth h1`: the "Limes console" title.
let auth_title_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "19px"),
  @css.rule(@css.Margin, "0 0 8px"),
  @css.rule(@css.FontWeight, "650"),
])

///|
/// `.auth .hint`: the instruction paragraph under the title.
let auth_hint_style : @css.Style = @css.create([
  @css.rule(@css.LineHeight, "1.55"),
])

///|
/// `.row`: the token field + Connect button row (and the error screen's button row).
let row_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.MarginTop, "14px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.token-input`: the console bearer token field.
let token_input_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "1"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Padding, "9px 11px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text)"),
])

///|
/// `.auth .notice`: the auth/error notice gets the old 10 px top margin.
let auth_notice_style : @css.Style = @css.create([
  @css.rule(@css.MarginTop, "10px"),
])

// ---------------------------------------------------------------------------------------
// Detail pane
// ---------------------------------------------------------------------------------------

///|
/// `.detail-host`: the right pane below the connection banner and notice.
let detail_host_style : @css.Style = @css.create([
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.MinHeight, "0"),
  @css.rule(@css.Padding, "18px 22px"),
  @css.rule(@css.Gap, "10px"),
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule_media("max-width:900px", @css.Padding, "14px"),
  @css.rule_media("max-width:520px", @css.Padding, "12px"),
])

///|
/// `.connection`: the non-blocking "console unreachable" banner; hidden while empty.
let connection_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.Padding, "9px 12px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule_on(@css.Empty, @css.Display, "none"),
])

///|
/// `.pane`: the scrolling detail body (shares the right-pane scroll look).
let pane_style : @css.Style = scroll_pane_style

///|
/// `.detail-head`: title block + Files/Stop session actions.
let detail_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "flex-start"),
  @css.rule(@css.JustifyContent, "space-between"),
  @css.rule(@css.Gap, "12px"),
  @css.rule(@css.Padding, "0 0 10px"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.MarginBottom, "10px"),
])

///|
let detail_title_style : @css.Style = @css.create([
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.detail-head h2`: the session title; 18 px below 900 px.
let detail_head_title_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.FontSize, "20px"),
  @css.rule(@css.LineHeight, "1.3"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule_media("max-width:900px", @css.FontSize, "18px"),
])

///|
/// `.detail-head .delete{flex:none}`: the Stop session button keeps its width in the header row.
let detail_delete_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "none"),
])

///|
/// `.meta.endpoint`: the effective gateway endpoint pill (old `.meta.endpoint` overrides the
/// plain meta look).
let meta_endpoint_style : @css.Style = @css.create([
  @css.rule(@css.Display, "inline-block"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "6px"),
  @css.rule(@css.Padding, "5px 8px"),
  @css.rule(@css.Margin, "0 0 8px"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.summary`: the model's summary paragraph.
let summary_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.55"),
  @css.rule(@css.Margin, "0 0 10px"),
  @css.rule(@css.Padding, "10px 12px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.WhiteSpace, "pre-wrap"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.subtasks-label`: the small uppercase section label (containers / recent pod events /
/// subtasks).
let subtasks_label_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.TextTransform, "uppercase"),
  @css.rule(@css.LetterSpacing, ".08em"),
  @css.rule(@css.Margin, "14px 0 4px"),
])

///|
/// `.subtasks`: the subtask / diagnostic list.
let subtasks_list_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0 0 10px"),
  @css.rule(@css.Padding, "0"),
])

///|
/// `.subtasks li`: one subtask/diagnostic row, with the last row's divider removed.
let subtask_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Padding, "6px 0"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule_on(@css.LastChild, @css.BorderBottom, "none"),
])

///|
/// `.failure`: the bounded failure diagnostics box.
let failure_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--danger-bg)"),
  @css.rule(@css.Border, "1px solid var(--danger-border)"),
  @css.rule(@css.BorderRadius, "9px"),
  @css.rule(@css.Padding, "10px 12px"),
  @css.rule(@css.Margin, "10px 0"),
])

///|
/// `.failure .failure-head`: the failure headline (on the `notice failure-head` paragraph).
let failure_head_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Margin, "0 0 4px"),
  @css.rule(@css.FontSize, "12.5px"),
])

///|
/// `.failure .hint`: the "no recent pod events" hint inside the failure box.
let failure_hint_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "6px 0 0"),
])

///|
/// `.failure .subtasks li`: the diagnostic rows inside the failure box are lighter red with a
/// darker divider.
let failure_subtask_style : @css.Style = @css.create([
  @css.rule(@css.BorderBottomColor, "#3a1d24"),
  @css.rule(@css.Color, "#f0c6c6"),
])

// ---------------------------------------------------------------------------------------
// Timeline
// ---------------------------------------------------------------------------------------

///|
/// `#timeline`: the timeline event stack (old id selector).
let timeline_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.MarginTop, "6px"),
])

///|
/// `.ev`: one timeline row: sequence, kind and detail columns; narrower below 900 px.
let event_style : @css.Style = @css.create([
  @css.rule(@css.Display, "grid"),
  @css.rule(@css.GridTemplateColumns, "34px 76px minmax(0,1fr)"),
  @css.rule(@css.Gap, "10px"),
  @css.rule(@css.Padding, "8px 0"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.AlignItems, "start"),
  @css.rule_media(
    "max-width:900px",
    @css.GridTemplateColumns,
    "30px 64px minmax(0,1fr)",
  ),
  @css.rule_media("max-width:900px", @css.Gap, "8px"),
])

///|
/// `.seq`: the right-aligned monospace sequence number.
let event_seq_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--faint)"),
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.TextAlign, "right"),
  @css.rule(@css.PaddingTop, "2px"),
  @css.rule(@css.FontFamily, "var(--mono)"),
])

///|
/// `.kind`: the uppercase event-kind column label.
let event_kind_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.LetterSpacing, ".03em"),
  @css.rule(@css.TextTransform, "uppercase"),
  @css.rule(@css.PaddingTop, "1px"),
])

///|
/// `.k-model .kind{color:var(--ok)}`.
let kind_model_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
])

///|
/// `.k-tool .kind{color:var(--accent)}`.
let kind_tool_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--accent)"),
])

///|
/// `.k-human .kind{color:var(--warn)}`.
let kind_human_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
])

///|
/// `.k-status .kind{color:#c9a0ff}`.
let kind_status_style : @css.Style = @css.create([
  @css.rule(@css.Color, "#c9a0ff"),
])

///|
/// `.k-task .kind{color:#7fd1dc}`.
let kind_task_style : @css.Style = @css.create([
  @css.rule(@css.Color, "#7fd1dc"),
])

///|
/// `.k-done .kind{color:var(--ok)}`.
let kind_done_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
])

///|
/// `.k-system .kind{color:var(--muted)}`.
let kind_system_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
])

///|
/// `.k-unknown .kind{color:var(--faint)}`.
let kind_unknown_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--faint)"),
])

///|
/// `.ev .detail`: the pre-wrapped event detail column.
let event_detail_style : @css.Style = @css.create([
  @css.rule(@css.WhiteSpace, "pre-wrap"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.k-model .detail,.k-tool .detail`: model and tool details are monospace.
let event_detail_mono_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.LineHeight, "1.5"),
])

// ---------------------------------------------------------------------------------------
// Tool artifacts view
// ---------------------------------------------------------------------------------------

///|
/// `.tools-view`: the read-only Tool artifacts right pane (same scroll container).
let tools_view_style : @css.Style = scroll_pane_style

///|
/// `.tools-head`: the Tool artifacts heading + count + Refresh button.
let tools_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Padding, "0 0 10px"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.MarginBottom, "10px"),
])

///|
/// `.tools-head .cancel`: the Refresh button is pushed to the right and never shrinks.
let tools_head_cancel_style : @css.Style = @css.create([
  @css.rule(@css.MarginLeft, "auto"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.tools`: the tool artifact card stack.
let tools_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "10px"),
])

///|
/// `.tool`: one tool artifact card.
let tool_card_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "12px 14px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.tool-head`: name, version and visibility row.
let tool_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.MarginBottom, "6px"),
])

///|
/// `.tool-name`.
let tool_name_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "13.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.tool-version`.
let tool_version_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
])

///|
/// `.tool-visibility`: the visibility badge base.
let tool_visibility_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.WhiteSpace, "nowrap"),
])

///|
/// `.tool-visibility-shared`.
let tool_visibility_shared_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
  @css.rule(@css.Background, "var(--ok-bg)"),
  @css.rule(@css.BorderColor, "#1f3d2a"),
])

///|
/// `.tool-visibility-session`.
let tool_visibility_session_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border-strong)"),
])

///|
/// `.tool-description`.
let tool_description_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Margin, "0 0 8px"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.tool-server`.
let tool_server_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--accent-strong)"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.Margin, "0 0 8px"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.tool-digests`: the digest row.
let tool_digests_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Gap, "6px 12px"),
  @css.rule(@css.Margin, "0 0 8px"),
])

///|
/// `.tool-digest`.
let tool_digest_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.tool-permissions` and `.tool-allowlist`: the monospace permission lines; permissions are
/// text-soft, the allowlist muted.
fn tool_permission_rules(color : String) -> Array[@css.StyleRule] {
  [
    @css.rule(@css.FontFamily, "var(--mono)"),
    @css.rule(@css.FontSize, "11.5px"),
    @css.rule(@css.LineHeight, "1.5"),
    @css.rule(@css.Margin, "0 0 6px"),
    @css.rule(@css.OverflowWrap, "anywhere"),
    @css.rule(@css.Color, color),
  ]
}

///|
let tool_permissions_style : @css.Style = @css.create(
  tool_permission_rules("var(--text-soft)"),
)

///|
let tool_allowlist_style : @css.Style = @css.create(
  tool_permission_rules("var(--muted)"),
)

///|
/// `.tool-schema`: the collapsible input-schema block.
let tool_schema_style : @css.Style = @css.create([
  @css.rule(@css.MarginTop, "8px"),
  @css.rule(@css.BorderTop, "1px solid var(--border)"),
  @css.rule(@css.PaddingTop, "8px"),
])

///|
/// `.tool-schema summary`: the "input schema" toggle; old descendant selector, so atoms are on
/// the `<summary>` element.
let tool_schema_summary_style : @css.Style = @css.create([
  @css.rule(@css.Cursor, "pointer"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.FontWeight, "550"),
  @css.rule(@css.UserSelect, "none"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
])

///|
/// `.tool-schema-json`: the preformatted schema JSON.
let tool_schema_json_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "8px 0 0"),
  @css.rule(@css.Padding, "9px 10px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.WhiteSpace, "pre-wrap"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

// ---------------------------------------------------------------------------------------
// Composer (say bar)
// ---------------------------------------------------------------------------------------

///|
/// `.say`: the composer row; wraps below 520 px.
let say_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.AlignItems, "stretch"),
  @css.rule(@css.MarginTop, "2px"),
  @css.rule_media("max-width:520px", @css.FlexWrap, "wrap"),
])

///|
/// `.say-input`: the message box; full width below 520 px.
let say_input_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "1"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Padding, "10px 12px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule_on(@css.Placeholder, @css.Color, "var(--faint)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".42"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
  @css.rule_media("max-width:520px", @css.FlexBasis, "100%"),
])

// ---------------------------------------------------------------------------------------
// Style list for the combined sheet
// ---------------------------------------------------------------------------------------

///|
/// Every shell/view style declared in this file, including inactive variants and media rules.
fn shell_styles() -> Array[@css.Style] {
  [
    app_style, session_list_style, list_head_style, list_title_style, sessions_list_style,
    empty_style, session_style, session_selected_style, session_title_style, session_task_style,
    session_meta_style, session_id_style, session_stat_style, session_cost_style,
    status_style, status_running_style, status_done_style, status_failed_style, status_stopped_style,
    status_unknown_style, new_zone_style, new_button_style, new_form_style, new_task_style,
    new_model_style, new_actions_style, form_hint_style, link_style, tools_toggle_style,
    tools_toggle_pressed_style, auth_style, auth_title_style, auth_hint_style, row_style,
    token_input_style, auth_notice_style, detail_host_style, connection_style, detail_head_style,
    detail_title_style, detail_head_title_style, detail_delete_style, meta_endpoint_style,
    summary_style, subtasks_label_style, subtasks_list_style, subtask_style, failure_style,
    failure_head_style, failure_hint_style, failure_subtask_style, timeline_style,
    event_style, event_seq_style, event_kind_style, kind_model_style, kind_tool_style,
    kind_human_style, kind_status_style, kind_task_style, kind_done_style, kind_system_style,
    kind_unknown_style, event_detail_style, event_detail_mono_style, tools_head_style,
    tools_head_cancel_style, tools_list_style, tool_card_style, tool_head_style,
    tool_name_style, tool_version_style, tool_visibility_style, tool_visibility_shared_style,
    tool_visibility_session_style, tool_description_style, tool_server_style, tool_digests_style,
    tool_digest_style, tool_permissions_style, tool_allowlist_style, tool_schema_style,
    tool_schema_summary_style, tool_schema_json_style, say_style, say_input_style,
  ]
}

// ---------------------------------------------------------------------------------------
// Class helpers: existing markers first, generated atoms appended.
// ---------------------------------------------------------------------------------------

///|
fn app_class() -> String {
  luna_class("app", [app_style])
}

///|
fn session_list_class() -> String {
  luna_class("list", [session_list_style])
}

///|
fn list_head_class() -> String {
  luna_class("list-head", [list_head_style])
}

///|
fn list_title_class() -> String {
  luna_class("", [list_title_style])
}

///|
fn sessions_list_class() -> String {
  luna_class("", [sessions_list_style])
}

///|
fn empty_class() -> String {
  luna_class("empty", [empty_style])
}

///|
fn session_row_class(selected : Bool) -> String {
  let markers = if selected { "session selected" } else { "session" }
  luna_class(markers, [session_style, session_selected_style.when(selected)])
}

///|
fn session_title_class() -> String {
  luna_class("session-title", [session_title_style])
}

///|
fn session_task_class() -> String {
  luna_class("task", [session_task_style])
}

///|
fn session_meta_class() -> String {
  luna_class("session-meta", [session_meta_style])
}

///|
fn session_id_class() -> String {
  luna_class("id", [session_id_style])
}

///|
fn session_turns_class() -> String {
  luna_class("turns", [session_stat_style])
}

///|
fn session_cost_class() -> String {
  luna_class("cost", [session_cost_style])
}

///|
/// Maps the API status word to the same badge marker and colour variant as the old
/// `session_status_class`.
fn session_status_class(status : String) -> String {
  if status == "running" || status == "launching" {
    luna_class("status status-running", [status_style, status_running_style])
  } else if status == "done" || status == "exited" {
    luna_class("status status-done", [status_style, status_done_style])
  } else if status == "failed" {
    luna_class("status status-failed", [status_style, status_failed_style])
  } else if status == "stopped" {
    luna_class("status status-stopped", [status_style, status_stopped_style])
  } else {
    luna_class("status status-unknown", [status_style, status_unknown_style])
  }
}

///|
fn new_zone_class() -> String {
  luna_class("new-zone", [new_zone_style])
}

///|
fn new_button_class() -> String {
  luna_class("new", [new_button_style])
}

///|
fn new_form_class() -> String {
  luna_class("new-form", [new_form_style])
}

///|
fn new_task_class() -> String {
  luna_class("new-task", [new_task_style])
}

///|
fn new_model_class() -> String {
  luna_class("new-model", [new_model_style])
}

///|
fn new_actions_class() -> String {
  luna_class("new-actions", [new_actions_style])
}

///|
fn form_hint_class() -> String {
  luna_class("hint form-hint", [hint_style, form_hint_style])
}

///|
fn link_class() -> String {
  luna_class("link", [link_style])
}

///|
fn tools_toggle_class(pressed : Bool) -> String {
  luna_class("tools-toggle", [
    tools_toggle_style,
    tools_toggle_pressed_style.when(pressed),
  ])
}

///|
fn projects_toggle_class(pressed : Bool) -> String {
  luna_class("tools-toggle projects-toggle", [
    tools_toggle_style,
    tools_toggle_pressed_style.when(pressed),
  ])
}

///|
fn proposals_toggle_class(pressed : Bool) -> String {
  luna_class("tools-toggle proposals-toggle", [
    tools_toggle_style,
    tools_toggle_pressed_style.when(pressed),
  ])
}

///|
fn auth_class() -> String {
  luna_class("auth", [auth_style])
}

///|
fn auth_title_class() -> String {
  luna_class("", [auth_title_style])
}

///|
fn auth_hint_class() -> String {
  luna_class("hint", [hint_style, auth_hint_style])
}

///|
fn row_class() -> String {
  luna_class("row", [row_style])
}

///|
fn token_input_class() -> String {
  luna_class("token-input", [token_input_style])
}

///|
fn auth_notice_class() -> String {
  luna_class("notice", [notice_style, auth_notice_style])
}

///|
fn detail_host_class() -> String {
  luna_class("detail-host", [detail_host_style])
}

///|
fn connection_class() -> String {
  luna_class("connection", [connection_style])
}

///|
fn pane_class() -> String {
  luna_class("pane", [pane_style])
}

///|
fn detail_head_class() -> String {
  luna_class("detail-head", [detail_head_style])
}

///|
fn detail_title_class() -> String {
  luna_class("detail-title", [detail_title_style])
}

///|
fn detail_head_title_class() -> String {
  luna_class("", [detail_head_title_style])
}

///|
/// The detail header's Stop session button: `.delete`, `.armed` while confirming, and the old
/// `.detail-head .delete{flex:none}` atom.
fn detail_delete_class(armed : Bool) -> String {
  let markers = if armed { "delete armed" } else { "delete" }
  luna_class(markers, [
    delete_button_style,
    delete_armed_style.when(armed),
    detail_delete_style,
  ])
}

///|
fn meta_endpoint_class() -> String {
  luna_class("meta endpoint", [meta_endpoint_style])
}

///|
fn summary_class() -> String {
  luna_class("summary", [summary_style])
}

///|
fn subtasks_label_class() -> String {
  luna_class("subtasks-label", [subtasks_label_style])
}

///|
fn subtasks_list_class() -> String {
  luna_class("subtasks", [subtasks_list_style])
}

///|
fn diagnostics_list_class(kind : String) -> String {
  luna_class("subtasks diagnostics-" + kind, [subtasks_list_style])
}

///|
fn subtask_class() -> String {
  luna_class("subtask", [subtask_style])
}

///|
/// A failure diagnostic row: `subtask diagnostic` markers plus the lighter-red failure colours.
fn failure_subtask_class() -> String {
  luna_class("subtask diagnostic", [subtask_style, failure_subtask_style])
}

///|
fn failure_class() -> String {
  luna_class("failure", [failure_style])
}

///|
fn failure_head_class() -> String {
  luna_class("notice failure-head", [notice_style, failure_head_style])
}

///|
fn failure_hint_class() -> String {
  luna_class("hint", [hint_style, failure_hint_style])
}

///|
fn timeline_class() -> String {
  luna_class("", [timeline_style])
}

///|
fn timeline_row_class(kind : String) -> String {
  luna_class("ev k-" + kind, [event_style])
}

///|
fn timeline_seq_class() -> String {
  luna_class("seq", [event_seq_style])
}

///|
/// The kind label's colour is chosen from the normalised kind (`model`, `tool`, `human`,
/// `status`, `task`, `done`, `system`, `unknown`); the old `.k-model .kind` descendant
/// selectors become the colour atom on the kind span itself.
fn timeline_kind_class(kind : String) -> String {
  luna_class("kind", [
    event_kind_style,
    kind_model_style.when(kind == "model"),
    kind_tool_style.when(kind == "tool"),
    kind_human_style.when(kind == "human"),
    kind_status_style.when(kind == "status"),
    kind_task_style.when(kind == "task"),
    kind_done_style.when(kind == "done"),
    kind_system_style.when(kind == "system"),
    kind_unknown_style.when(kind == "unknown"),
  ])
}

///|
/// The detail column: model/tool rows switch to monospace (old `.k-model .detail,.k-tool
/// .detail`).
fn timeline_detail_class(kind : String) -> String {
  luna_class("detail", [
    event_detail_style,
    event_detail_mono_style.when(kind == "model" || kind == "tool"),
  ])
}

///|
fn tools_view_class() -> String {
  luna_class("tools-view", [tools_view_style])
}

///|
fn tools_head_class() -> String {
  luna_class("tools-head", [tools_head_style])
}

///|
fn tools_head_cancel_class() -> String {
  luna_class("cancel", [cancel_button_style, tools_head_cancel_style])
}

///|
fn tools_list_class() -> String {
  luna_class("tools", [tools_list_style])
}

///|
fn tool_card_class() -> String {
  luna_class("tool", [tool_card_style])
}

///|
fn tool_head_class() -> String {
  luna_class("tool-head", [tool_head_style])
}

///|
fn tool_name_class() -> String {
  luna_class("tool-name", [tool_name_style])
}

///|
fn tool_version_class() -> String {
  luna_class("tool-version", [tool_version_style])
}

///|
fn tool_visibility_class(visibility : String) -> String {
  luna_class("tool-visibility tool-visibility-" + visibility, [
    tool_visibility_style,
    tool_visibility_shared_style.when(visibility == "shared"),
    tool_visibility_session_style.when(visibility == "session"),
  ])
}

///|
fn tool_description_class() -> String {
  luna_class("tool-description", [tool_description_style])
}

///|
fn tool_server_class() -> String {
  luna_class("tool-server", [tool_server_style])
}

///|
fn tool_digests_class() -> String {
  luna_class("tool-digests", [tool_digests_style])
}

///|
fn tool_digest_class() -> String {
  luna_class("tool-digest", [tool_digest_style])
}

///|
fn tool_permissions_class() -> String {
  luna_class("tool-permissions", [tool_permissions_style])
}

///|
fn tool_allowlist_class() -> String {
  luna_class("tool-allowlist", [tool_allowlist_style])
}

///|
fn tool_schema_class() -> String {
  luna_class("tool-schema", [tool_schema_style])
}

///|
fn tool_schema_summary_class() -> String {
  luna_class("", [tool_schema_summary_style])
}

///|
fn tool_schema_json_class() -> String {
  luna_class("tool-schema-json", [tool_schema_json_style])
}

///|
fn say_class() -> String {
  luna_class("say", [say_style])
}

///|
fn say_input_class() -> String {
  luna_class("say-input", [say_input_style])
}
