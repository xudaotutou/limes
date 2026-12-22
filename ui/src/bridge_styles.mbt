///|
/// Luna CSS **Style API** definitions for the P2 local host-bridge panels (ADR 0034): the
/// New-session **Open a folder…** summary panel and the Files-view **Save to folder…** panel.
///
/// These declarations came from the P2 block that briefly lived in the hand-written
/// `ui/site/index.html` (v0.20.0 was authored before the v0.19.3 Luna CSS migration landed on
/// main); they now live here on the same architecture as every other view: top-level immutable
/// `@css.Style` values, marker classes first plus generated atomic classes, `.when` state
/// variants for the selected candidate, and the old `.snapshot-panel .hint` /
/// `.save-folder-panel .hint` descendant margins and the two 520 px responsive rules expressed
/// as atoms on the elements themselves.
///
/// `ui/site/index.html` stays the base/token layer only; `bridge_styles()` is included in
/// `luna_styles()` and the generated `#luna-css` sheet. The DOM keeps the P2 marker classes
/// (`snapshot-panel`, `save-folder-panel`, `save-candidate`, ...), and every helper below adds
/// the atomic classes those markers used to stand for.

// ---------------------------------------------------------------------------------------
// Open a folder… (New session): attach-row button and the snapshot summary panel
// ---------------------------------------------------------------------------------------

///|
/// `.open-folder`: the Open a folder… button sits beside Attach files and takes the shared
/// `.attach-button` look plus `flex:none`.
let open_folder_style : @css.Style = @css.create([@css.rule(@css.Flex, "none")])

///|
/// `.snapshot-panel`: the inline summary panel under the New form's attach row.
let snapshot_panel_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.Margin, "8px 0"),
  @css.rule(@css.Padding, "9px 10px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "9px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.snapshot-head`.
let snapshot_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.snapshot-name`: the folder's display name (never a path).
let snapshot_name_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.snapshot-summary`: "N files, X MB; skipped M entries".
let snapshot_summary_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.snapshot-skipped`: the bounded scroll list of skipped entries.
let snapshot_skipped_style : @css.Style = @css.create([
  @css.rule(@css.MaxHeight, "120px"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "2px"),
  @css.rule(@css.Padding, "6px 8px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "7px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule(@css.Color, "var(--muted)"),
])

///|
/// `.snapshot-skipped li`: long paths wrap inside the bounded list (the old descendant rule
/// becomes an atom on each item).
let snapshot_skipped_item_style : @css.Style = @css.create([
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.snapshot-actions`.
let snapshot_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.AlignItems, "center"),
])

///|
/// `.snapshot-panel .hint`, `.save-folder-panel .hint`: the helper lines inside the P2 panels
/// have no margin (composed on top of the shared `hint_style`).
let panel_hint_margin_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
])

///|
/// `.snapshot-actions .create, .snapshot-actions .cancel` and
/// `.save-actions .create, .save-actions .cancel` at 520 px: the panel action buttons share the
/// row (`flex:1 1 auto`). This atom is composed on top of the shared create/cancel styles.
let panel_action_media_style : @css.Style = @css.create([
  @css.rule_media("max-width:520px", @css.Flex, "1 1 auto"),
])

// ---------------------------------------------------------------------------------------
// Save to folder… (Files view): the inline panel, candidates, destination, warning and actions
// ---------------------------------------------------------------------------------------

///|
/// `.save-folder-panel`: the inline Save-to-folder panel below the Files header.
let save_folder_panel_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Margin, "0 0 10px"),
  @css.rule(@css.Padding, "11px 12px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.save-panel-head`.
let save_panel_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.save-panel-title`: the "Save to folder" heading.
let save_panel_title_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "13px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
])

///|
/// `.save-panel-actions`: the panel's Refresh and Choose folder… buttons; at 520 px the row
/// takes the full width and drops the auto left margin.
let save_panel_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginLeft, "auto"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule_media("max-width:520px", @css.Width, "100%"),
  @css.rule_media("max-width:520px", @css.MarginLeft, "0"),
])

///|
/// `.save-candidates`: the bounded scroll list of artifact/changed-file checkboxes.
let save_candidates_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "3px"),
  @css.rule(@css.MaxHeight, "220px"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.Padding, "6px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--bg)"),
])

///|
/// `.save-candidate`: one candidate row; hover uses `--panel-2`, and the selected state
/// (checked) replaces the background with `--accent-soft`.
let save_candidate_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "7px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Padding, "4px 5px"),
  @css.rule(@css.BorderRadius, "6px"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-2)"),
])

///|
/// `.save-candidate.selected`.
let save_candidate_selected_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--accent-soft)"),
])

///|
/// `.save-check`: the candidate checkbox.
let save_check_style : @css.Style = @css.create([
  @css.rule(@css.AccentColor, "var(--accent)"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.save-candidate-label`: checkbox label with the workspace-relative path and kind.
let save_candidate_label_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Cursor, "pointer"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.save-candidate-path`: the long path wraps.
let save_candidate_path_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.save-dest-row`: the destination line and picker-waiting hint.
let save_dest_row_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.MinHeight, "18px"),
])

///|
/// `.save-destination`: `Destination: <name>` (the display name only, never a path).
let save_destination_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.save-warning`: the explicit overwrite / changed-since-snapshot warning shown before any
/// write that would replace a destination file.
let save_warning_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.Padding, "8px 10px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Border, "1px solid #5a4a29"),
  @css.rule(@css.Background, "#241e12"),
  @css.rule(@css.Color, "var(--warn)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.LineHeight, "1.45"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.save-actions`: Save / Overwrite and save / Cancel; at 520 px the row takes the full width.
let save_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule_media("max-width:520px", @css.Width, "100%"),
])

// ---------------------------------------------------------------------------------------
// Style list for the combined sheet
// ---------------------------------------------------------------------------------------

///|
/// Every P2 bridge style declared in this file, including inactive variants and media rules.
fn bridge_styles() -> Array[@css.Style] {
  [
    open_folder_style, snapshot_panel_style, snapshot_head_style, snapshot_name_style,
    snapshot_summary_style, snapshot_skipped_style, snapshot_skipped_item_style,
    snapshot_actions_style, panel_hint_margin_style, panel_action_media_style, save_folder_panel_style,
    save_panel_head_style, save_panel_title_style, save_panel_actions_style, save_candidates_style,
    save_candidate_style, save_candidate_selected_style, save_check_style, save_candidate_label_style,
    save_candidate_path_style, save_dest_row_style, save_destination_style, save_warning_style,
    save_actions_style,
  ]
}

// ---------------------------------------------------------------------------------------
// Class helpers: existing marker classes first, generated atoms appended.
// ---------------------------------------------------------------------------------------

///|
/// The Open a folder… button: the shared attach-button look plus `open-folder` and `flex:none`.
fn open_folder_button_class() -> String {
  luna_class("attach-button open-folder", [
    attach_button_style, open_folder_style,
  ])
}

///|
fn snapshot_panel_class() -> String {
  luna_class("snapshot-panel", [snapshot_panel_style])
}

///|
fn snapshot_head_class() -> String {
  luna_class("snapshot-head", [snapshot_head_style])
}

///|
fn snapshot_name_class() -> String {
  luna_class("snapshot-name", [snapshot_name_style])
}

///|
fn snapshot_summary_class() -> String {
  luna_class("snapshot-summary", [snapshot_summary_style])
}

///|
fn snapshot_skipped_class() -> String {
  luna_class("snapshot-skipped", [snapshot_skipped_style])
}

///|
/// One skipped entry `<li>`: an atom-only class (the old `.snapshot-skipped li` rule).
fn snapshot_skipped_item_class() -> String {
  luna_class("", [snapshot_skipped_item_style])
}

///|
fn snapshot_actions_class() -> String {
  luna_class("snapshot-actions", [snapshot_actions_style])
}

///|
/// A hint inside the Open-a-folder or Save-to-folder panel: the shared `hint` look with no
/// margin (the old `.snapshot-panel .hint` / `.save-folder-panel .hint`).
fn panel_hint_class() -> String {
  luna_class("hint", [hint_style, panel_hint_margin_style])
}

///|
/// The Snapshot N files button: `create` markers + the shared button atoms + the 520 px
/// action-fill atom.
fn snapshot_confirm_class() -> String {
  luna_class("create", [create_button_style, panel_action_media_style])
}

///|
/// The snapshot panel's Cancel button: `cancel` markers + shared button atoms + the 520 px
/// action-fill atom.
fn snapshot_cancel_class() -> String {
  luna_class("cancel", [cancel_button_style, panel_action_media_style])
}

///|
/// The Files view's Save to folder… button: `cancel files-save-folder` markers + the shared
/// cancel button atoms.
fn files_save_folder_class() -> String {
  luna_class("cancel files-save-folder", [cancel_button_style])
}

///|
fn save_folder_panel_class() -> String {
  luna_class("save-folder-panel", [save_folder_panel_style])
}

///|
fn save_panel_head_class() -> String {
  luna_class("save-panel-head", [save_panel_head_style])
}

///|
fn save_panel_title_class() -> String {
  luna_class("save-panel-title", [save_panel_title_style])
}

///|
fn save_panel_actions_class() -> String {
  luna_class("save-panel-actions", [save_panel_actions_style])
}

///|
fn save_candidates_class() -> String {
  luna_class("save-candidates", [save_candidates_style])
}

///|
/// `save-candidate` or `save-candidate selected` (the checked state swaps the hover/background
/// group for `--accent-soft`).
fn save_candidate_class(checked : Bool) -> String {
  let markers = if checked {
    "save-candidate selected"
  } else {
    "save-candidate"
  }
  luna_class(markers, [
    save_candidate_style,
    save_candidate_selected_style.when(checked),
  ])
}

///|
fn save_check_class() -> String {
  luna_class("save-check", [save_check_style])
}

///|
fn save_candidate_label_class() -> String {
  luna_class("save-candidate-label", [save_candidate_label_style])
}

///|
fn save_candidate_path_class() -> String {
  luna_class("save-candidate-path", [save_candidate_path_style])
}

///|
fn save_dest_row_class() -> String {
  luna_class("save-dest-row", [save_dest_row_style])
}

///|
fn save_destination_class() -> String {
  luna_class("save-destination", [save_destination_style])
}

///|
fn save_warning_class() -> String {
  luna_class("save-warning", [save_warning_style])
}

///|
fn save_actions_class() -> String {
  luna_class("save-actions", [save_actions_style])
}

///|
/// The Save / Overwrite and save buttons: `create` markers + shared button atoms + the 520 px
/// action-fill atom.
fn save_action_create_class() -> String {
  luna_class("create", [create_button_style, panel_action_media_style])
}

///|
/// The Save-to-folder panel's Cancel button: `cancel` markers + shared button atoms + the
/// 520 px action-fill atom.
fn save_action_cancel_class() -> String {
  luna_class("cancel", [cancel_button_style, panel_action_media_style])
}
