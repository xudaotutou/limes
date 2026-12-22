///|
/// Luna CSS **Style API** definitions for the session file views: the New-form attachment and
/// source controls, Files (Sources / Workspace / Outputs / Diff tabs, workspace tree, preview,
/// artifacts), the composer's human-file zone, P1b Git actions and the Projects view.
///
/// Every declaration came from the old static `ui/site/index.html`; descendant selectors there
/// (`.staged-file.state-failed .staged-state`, `.tree-dir .file-name`, `.artifact-card
/// .file-meta`, `.human-file .file-meta`, `.human-staged-actions .staged-remove`, `.project-form
/// .hint`, `.files-head h2`) became atomic classes on the elements themselves, and the dynamic
/// state modifiers (`.active`, `.selected`, `.tree-file`, `.tree-dir`, `.state-*`) are chosen by
/// the helpers with `.when(bool)`.
///
/// Top-level immutable `@css.Style` values only: helpers combine them; no style is built inside
/// a render callback.

// ---------------------------------------------------------------------------------------
// New-form attachments, shell consent, repository and project source controls
// ---------------------------------------------------------------------------------------

///|
/// `.attach-row`: the Attach files label, hidden file input and drop hint.
let attach_row_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.attach-button`: the Attach files `<label>`.
let attach_button_style : @css.Style = @css.create([
  @css.rule(@css.Display, "inline-block"),
  @css.rule(@css.Padding, "6px 10px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--panel-3)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule(@css.Cursor, "pointer"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
  @css.rule_on(@css.Hover, @css.Background, "#202838"),
])

///|
/// `.new-files`: the native file picker (visually compact, still focusable).
let new_files_style : @css.Style = @css.create([
  @css.rule(@css.MaxWidth, "100%"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
])

///|
/// `.attach-hint`: "or drop files on this form".
let attach_hint_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--faint)"),
])

///|
/// `.staged-files`: the staged upload list.
let staged_files_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "4px"),
])

///|
/// `.staged-file`: one staged upload chip (also the human-file chip).
let staged_file_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Padding, "5px 8px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "7px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.staged-name`: the truncated file name.
let staged_name_style : @css.Style = @css.create([
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Overflow, "hidden"),
  @css.rule(@css.TextOverflow, "ellipsis"),
  @css.rule(@css.WhiteSpace, "nowrap"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text-soft)"),
])

///|
/// `.staged-size`.
let staged_size_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.staged-state` base; the old `.staged-file.state-failed .staged-state` and
/// `.staged-file.state-uploaded .staged-state` rules become colour variants selected by
/// `staged_state_class(state)`.
let staged_state_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Flex, "none"),
])

///|
let staged_state_failed_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--danger)"),
])

///|
let staged_state_uploaded_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--ok)"),
])

///|
/// `.staged-remove`: the Remove button on a staged chip.
let staged_remove_style : @css.Style = @css.create([
  @css.rule(@css.MarginLeft, "auto"),
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.Padding, "2px 7px"),
  @css.rule(@css.BorderRadius, "6px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule_on(@css.Hover, @css.Color, "var(--danger)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--danger-border)"),
  @css.rule_on(@css.Hover, @css.Background, "var(--danger-bg)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".4"),
])

///|
/// `.human-staged-actions .staged-remove{margin-left:0}`: the Remove inside the human chip's
/// action group is not pushed to the right (the group itself is).
let human_staged_remove_style : @css.Style = @css.create([
  @css.rule(@css.MarginLeft, "0"),
])

///|
/// `.shell-toggle`: the Run commands checkbox row.
let shell_toggle_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
])

///|
/// `.allow-shell`: the Run commands checkbox accent.
let allow_shell_style : @css.Style = @css.create([
  @css.rule(@css.AccentColor, "var(--accent)"),
])

///|
/// `.shell-label`.
let shell_label_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontWeight, "550"),
])

///|
/// `.shell-needed`: the warning colour on the consent hint while a source lacks Run commands.
let shell_needed_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--warn)"),
])

///|
/// `.files-toggle`: the detail header's Files button.
let files_toggle_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "7px 11px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Flex, "none"),
  @css.rule_on(":hover:not(:disabled)", @css.Background, "var(--panel-2)"),
  @css.rule_on(":hover:not(:disabled)", @css.Color, "var(--text)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".45"),
])

///|
/// `.detail-actions`: the Files + Stop session button group in the detail header.
let detail_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.new-source-label`: the uppercase Repository / Project labels.
let new_source_label_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.TextTransform, "uppercase"),
  @css.rule(@css.LetterSpacing, ".05em"),
])

///|
let new_repo_url_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "8px 9px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Flex, "1 1 170px"),
])

///|
let new_repo_ref_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "8px 9px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Flex, "1 1 110px"),
])

///|
let new_project_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "8px 9px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Flex, "1 1 180px"),
])

///|
/// `.project-field`: the project form's inputs (`width:100%`).
let project_field_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "8px 9px"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Width, "100%"),
])

///|
/// `.project-instructions-input`: the taller instructions textarea.
let project_instructions_input_style : @css.Style = @css.create([
  @css.rule(@css.MinHeight, "70px"),
  @css.rule(@css.Resize, "vertical"),
])

///|
/// `.new-repo-row,.new-project-row`: the Repository / Project label + control rows.
let new_source_row_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.new-source-hint`: the one-source-per-session hint (no margin).
let new_source_hint_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
])

///|
/// `.push-input`: the optional branch name next to Push branch.
let push_input_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "5px 8px"),
  @css.rule(@css.BorderRadius, "7px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--bg)"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.MinWidth, "150px"),
  @css.rule(@css.Flex, "1 1 170px"),
  @css.rule(@css.MaxWidth, "260px"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".5"),
])

// ---------------------------------------------------------------------------------------
// Files view: header, tabs, body, lists and the shared row card
// ---------------------------------------------------------------------------------------

///|
/// `.files-view`: the Files/Projects right pane (same scroll container as the detail pane).
let files_view_style : @css.Style = scroll_pane_style

///|
/// `.files-head`: the Files/Projects/Proposals heading row.
let files_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Padding, "0 0 10px"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.MarginBottom, "10px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.files-actions`: the Refresh/Close group pushed to the right.
let files_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginLeft, "auto"),
])

///|
/// `.files-tabs`: the Sources / Workspace / Outputs / Diff tab strip.
let files_tabs_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "4px"),
  @css.rule(@css.BorderBottom, "1px solid var(--border)"),
  @css.rule(@css.MarginBottom, "10px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.files-tab`: one tab. Hover and the `.active` state are part of the same style: `.active`
/// is a `.when` variant that replaces the colour group (so it wins over hover, as the old later
/// `.files-tab.active` rule did).
let files_tab_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "7px 12px"),
  @css.rule(@css.Border, "1px solid transparent"),
  @css.rule(@css.BorderBottom, "none"),
  @css.rule(@css.BorderRadius, "8px 8px 0 0"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
])

///|
/// `.files-tab.active`.
let files_tab_active_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.BorderColor, "var(--border)"),
  @css.rule(@css.Color, "#cfe3ff"),
])

///|
/// `.files-body`: the active tab's body wrapper.
let files_body_style : @css.Style = @css.create([@css.rule(@css.MinHeight, "0")])

///|
/// `.file-list`: the Sources / workspace tree stack.
let file_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "4px"),
  @css.rule(@css.Margin, "8px 0"),
])

///|
/// The old shared row card `.source-row,.tree-entry,.artifact-card`; each helper below composes
/// this with its own modifier/state styles.
let row_card_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "10px"),
  @css.rule(@css.Padding, "7px 9px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.source-git`: a git source row gets the stronger border.
let source_git_style : @css.Style = @css.create([
  @css.rule(@css.BorderColor, "var(--border-strong)"),
])

///|
/// `.tree-file`: a selectable workspace file row. It repeats the row-card background and border
/// so the hover/focus declarations share the same property group as their base values (Luna
/// composes a property group as a whole).
let tree_file_style : @css.Style = @css.create([
  @css.rule(@css.Cursor, "pointer"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-2)"),
  @css.rule_on(@css.Hover, @css.BorderColor, "var(--border-strong)"),
  @css.rule_on(@css.FocusVisible, @css.Background, "var(--panel-2)"),
  @css.rule_on(@css.FocusVisible, @css.BorderColor, "var(--border-strong)"),
])

///|
/// `.tree-file.selected`.
let tree_file_selected_style : @css.Style = @css.create([
  @css.rule(@css.Background, "var(--accent-soft)"),
  @css.rule(@css.BorderColor, "#2c4f7d"),
])

///|
/// `.tree-dir`: a directory row is transparent and slightly shorter vertically.
let tree_dir_style : @css.Style = @css.create([
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.BorderColor, "transparent"),
  @css.rule(@css.PaddingTop, "4px"),
  @css.rule(@css.PaddingBottom, "4px"),
])

///|
/// `.artifact-card`: wraps its title and meta rows.
let artifact_card_style : @css.Style = @css.create([
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.file-main`: the name + meta stack inside a row.
let file_main_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "2px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Flex, "1"),
])

///|
/// `.file-name`.
let file_name_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.tree-dir .file-name`: directory names are muted monospace 11.5 px.
let tree_dir_file_name_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11.5px"),
])

///|
/// `.file-meta`.
let file_meta_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.git-url,.git-commit`: the git source facts are monospace 10.5 px.
let git_meta_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "10.5px"),
])

///|
/// `.git-commit`: the resolved commit is text-soft rather than muted.
let git_commit_style : @css.Style = @css.create([
  @css.rule(@css.Color, "var(--text-soft)"),
])

///|
/// `.human-file .file-meta`: human file paths are monospace 10.5 px.
let human_file_meta_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "10.5px"),
])

///|
/// `.artifact-card .file-meta{flex-basis:100%}`: the artifact meta line gets its own row.
let artifact_meta_style : @css.Style = @css.create([
  @css.rule(@css.FlexBasis, "100%"),
])

///|
/// `.file-kind`: the small uppercase FILE/DIR label on a tree row.
let file_kind_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10px"),
  @css.rule(@css.Color, "var(--faint)"),
  @css.rule(@css.TextTransform, "uppercase"),
  @css.rule(@css.LetterSpacing, ".06em"),
  @css.rule(@css.Flex, "none"),
])

// ---------------------------------------------------------------------------------------
// Workspace meta, preview, artifacts and diff
// ---------------------------------------------------------------------------------------

///|
/// `.workspace-meta`: the root/diff-state/count pill row.
let workspace_meta_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Margin, "8px 0 6px"),
])

///|
/// `.pill`.
let pill_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.Padding, "1px 8px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.Background, "var(--panel-2)"),
])

///|
/// `.preview`: the shared Workspace/Outputs preview card.
let preview_style : @css.Style = @css.create([
  @css.rule(@css.MarginTop, "14px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.Padding, "10px 12px"),
  @css.rule(@css.Background, "var(--panel)"),
])

///|
/// `.preview-head`: the preview title + origin line.
let preview_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "baseline"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.MarginBottom, "6px"),
])

///|
/// `.preview-title`.
let preview_title_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.preview-text`: the monospace text preview.
let preview_text_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "6px 0 0"),
  @css.rule(@css.Padding, "10px"),
  @css.rule(@css.MaxHeight, "420px"),
  @css.rule(@css.MinHeight, "80px"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.Resize, "vertical"),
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

///|
/// `.preview-image`: the raster image preview.
let preview_image_style : @css.Style = @css.create([
  @css.rule(@css.Display, "block"),
  @css.rule(@css.MaxWidth, "100%"),
  @css.rule(@css.MaxHeight, "420px"),
  @css.rule(@css.Margin, "6px 0 0"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Background, "var(--panel-2)"),
])

///|
/// `.preview-message`: the info/error line under the preview head.
let preview_message_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "6px 0 0"),
])

///|
/// `.preview-actions`: Download / Keep as output.
let preview_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginTop, "10px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.artifact-list`: the Outputs artifact stack.
let artifact_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Margin, "8px 0"),
])

///|
/// `.artifact-head`.
let artifact_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.MinWidth, "0"),
  @css.rule(@css.Flex, "1"),
])

///|
/// `.artifact-title`.
let artifact_title_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "12.5px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.artifact-from`: the origin badge (output / pinned / declared).
let artifact_from_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.artifact-actions`.
let artifact_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.diff-text`: the preformatted workspace diff.
let diff_text_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "8px 0"),
  @css.rule(@css.Padding, "10px"),
  @css.rule(@css.MinHeight, "120px"),
  @css.rule(@css.Overflow, "auto"),
  @css.rule(@css.Resize, "vertical"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11.5px"),
  @css.rule(@css.LineHeight, "1.5"),
  @css.rule(@css.WhiteSpace, "pre"),
  @css.rule(@css.OverflowWrap, "normal"),
])

// ---------------------------------------------------------------------------------------
// Composer human-file zone
// ---------------------------------------------------------------------------------------

///|
/// `.human-attach`: the composer's Attach file button.
let human_attach_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "9px 11px"),
  @css.rule(@css.BorderRadius, "8px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "transparent"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule(@css.Flex, "none"),
  @css.rule_on(":hover:not(:disabled)", @css.Background, "var(--panel-2)"),
  @css.rule_on(":hover:not(:disabled)", @css.Color, "var(--text)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".45"),
  @css.rule_on(@css.Disabled, @css.Cursor, "default"),
])

///|
/// `.human-file-input`: the visually hidden `<input type=file>`.
let human_file_input_style : @css.Style = @css.create([
  @css.rule(@css.Position, "absolute"),
  @css.rule(@css.Width, "1px"),
  @css.rule(@css.Height, "1px"),
  @css.rule(@css.Opacity, "0"),
  @css.rule(@css.PointerEvents, "none"),
])

///|
/// `.human-zone`: the staged + attached human-file area under the composer.
let human_zone_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginTop, "2px"),
])

///|
/// `.human-file-list`: the staged or attached human-file rows.
let human_file_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "4px"),
])

///|
/// `.human-staged-actions`: the Retry/Remove group on a failed human chip.
let human_staged_actions_style : @css.Style = @css.create([
  @css.rule(@css.MarginLeft, "auto"),
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "4px"),
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.AlignItems, "center"),
])

///|
/// `.human-retry`.
let human_retry_style : @css.Style = @css.create([
  @css.rule(@css.Flex, "none"),
  @css.rule(@css.Padding, "2px 7px"),
  @css.rule(@css.BorderRadius, "6px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(":hover:not(:disabled)", @css.Background, "var(--panel-3)"),
  @css.rule_on(":hover:not(:disabled)", @css.Color, "var(--text)"),
  @css.rule_on(@css.Disabled, @css.Opacity, ".4"),
])

// ---------------------------------------------------------------------------------------
// Git actions and Projects view
// ---------------------------------------------------------------------------------------

///|
/// `.files-git-actions`: Download patch + push branch controls.
let files_git_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
  @css.rule(@css.Margin, "0 0 10px"),
])

///|
/// `.project-list`.
let project_list_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.Margin, "0 0 14px"),
])

///|
/// `.project-card`.
let project_card_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "4px"),
  @css.rule(@css.Padding, "10px 12px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.MinWidth, "0"),
])

///|
/// `.project-head`.
let project_head_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.AlignItems, "center"),
  @css.rule(@css.Gap, "8px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.project-name`.
let project_name_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "13px"),
  @css.rule(@css.FontWeight, "650"),
  @css.rule(@css.Color, "var(--text)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
])

///|
/// `.project-ref`: the ref/default-branch badge.
let project_ref_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--muted)"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Padding, "1px 7px"),
  @css.rule(@css.Flex, "none"),
])

///|
/// `.project-url`: the repository URL line (monospace 11 px on top of `.file-meta`).
let project_url_style : @css.Style = @css.create([
  @css.rule(@css.FontFamily, "var(--mono)"),
  @css.rule(@css.FontSize, "11px"),
])

///|
/// `.project-instructions`.
let project_instructions_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "2px 0 0"),
  @css.rule(@css.FontSize, "12px"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.OverflowWrap, "anywhere"),
  @css.rule(@css.WhiteSpace, "pre-wrap"),
])

///|
/// `.project-times`.
let project_times_style : @css.Style = @css.create([
  @css.rule(@css.FontSize, "10.5px"),
  @css.rule(@css.Color, "var(--faint)"),
])

///|
/// `.project-actions`.
let project_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
  @css.rule(@css.MarginTop, "6px"),
  @css.rule(@css.FlexWrap, "wrap"),
])

///|
/// `.project-form`: the create-project card.
let project_form_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.FlexDirection, "column"),
  @css.rule(@css.Gap, "7px"),
  @css.rule(@css.Padding, "12px"),
  @css.rule(@css.Border, "1px solid var(--border)"),
  @css.rule(@css.BorderRadius, "10px"),
  @css.rule(@css.Background, "var(--panel)"),
  @css.rule(@css.MaxWidth, "640px"),
])

///|
/// `.project-form-title`.
let project_form_title_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
  @css.rule(@css.FontSize, "13px"),
  @css.rule(@css.FontWeight, "650"),
])

///|
/// `.project-form-actions`.
let project_form_actions_style : @css.Style = @css.create([
  @css.rule(@css.Display, "flex"),
  @css.rule(@css.Gap, "6px"),
])

///|
/// `.project-form .hint{margin:0}`: the hint inside the project form has no margin.
let project_form_hint_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0"),
])

///|
/// `.project-tag`: the detail's project link line (on `meta project-tag`).
let project_tag_style : @css.Style = @css.create([
  @css.rule(@css.Margin, "0 0 6px"),
])

///|
/// `.project-link`: the project chip button in the detail header.
let project_link_style : @css.Style = @css.create([
  @css.rule(@css.Padding, "2px 8px"),
  @css.rule(@css.BorderRadius, "999px"),
  @css.rule(@css.Border, "1px solid var(--border-strong)"),
  @css.rule(@css.Background, "var(--panel-2)"),
  @css.rule(@css.Color, "var(--text-soft)"),
  @css.rule(@css.FontSize, "11px"),
  @css.rule(@css.FontWeight, "600"),
  @css.rule_on(@css.Hover, @css.Background, "var(--panel-3)"),
  @css.rule_on(@css.Hover, @css.Color, "var(--text)"),
])

// ---------------------------------------------------------------------------------------
// Style list for the combined sheet
// ---------------------------------------------------------------------------------------

///|
/// Every files/Projects/Git style declared in this file, including inactive variants and media.
fn files_styles() -> Array[@css.Style] {
  [
    attach_row_style, attach_button_style, new_files_style, attach_hint_style, staged_files_style,
    staged_file_style, staged_name_style, staged_size_style, staged_state_style,
    staged_state_failed_style, staged_state_uploaded_style, staged_remove_style,
    human_staged_remove_style, shell_toggle_style, allow_shell_style, shell_label_style,
    shell_needed_style, files_toggle_style, detail_actions_style, new_source_label_style,
    new_repo_url_style, new_repo_ref_style, new_project_style, project_field_style,
    project_instructions_input_style, new_source_row_style, new_source_hint_style,
    push_input_style, files_view_style, files_head_style, files_actions_style, files_tabs_style,
    files_tab_style, files_tab_active_style, files_body_style, file_list_style, row_card_style,
    source_git_style, tree_file_style, tree_file_selected_style, tree_dir_style,
    artifact_card_style, file_main_style, file_name_style, tree_dir_file_name_style,
    file_meta_style, git_meta_style, git_commit_style, human_file_meta_style, artifact_meta_style,
    file_kind_style, workspace_meta_style, pill_style, preview_style, preview_head_style,
    preview_title_style, preview_text_style, preview_image_style, preview_message_style,
    preview_actions_style, artifact_list_style, artifact_head_style, artifact_title_style,
    artifact_from_style, artifact_actions_style, diff_text_style, human_attach_style,
    human_file_input_style, human_zone_style, human_file_list_style, human_staged_actions_style,
    human_retry_style, files_git_actions_style, project_list_style, project_card_style,
    project_head_style, project_name_style, project_ref_style, project_url_style,
    project_instructions_style, project_times_style, project_actions_style, project_form_style,
    project_form_title_style, project_form_actions_style, project_form_hint_style,
    project_tag_style, project_link_style,
  ]
}

// ---------------------------------------------------------------------------------------
// Class helpers: existing markers first, generated atoms appended.
// ---------------------------------------------------------------------------------------

///|
fn attach_row_class() -> String {
  luna_class("attach-row", [attach_row_style])
}

///|
fn attach_button_class() -> String {
  luna_class("attach-button", [attach_button_style])
}

///|
fn new_files_class() -> String {
  luna_class("new-files", [new_files_style])
}

///|
fn attach_hint_class() -> String {
  luna_class("attach-hint", [attach_hint_style])
}

///|
fn staged_files_class() -> String {
  luna_class("staged-files", [staged_files_style])
}

///|
fn staged_row_class(state : String) -> String {
  luna_class("staged-file state-" + state, [staged_file_style])
}

///|
fn human_staged_row_class(state : String) -> String {
  luna_class("staged-file human-staged state-" + state, [staged_file_style])
}

///|
fn staged_name_class() -> String {
  luna_class("staged-name", [staged_name_style])
}

///|
fn staged_size_class() -> String {
  luna_class("staged-size", [staged_size_style])
}

///|
/// The state text of a staged chip: failed is red, uploaded is green, anything else is muted.
fn staged_state_class(state : String) -> String {
  luna_class("staged-state", [
    staged_state_style,
    staged_state_failed_style.when(state == "failed"),
    staged_state_uploaded_style.when(state == "uploaded"),
  ])
}

///|
fn staged_remove_class() -> String {
  luna_class("staged-remove", [staged_remove_style])
}

///|
fn human_staged_remove_class() -> String {
  luna_class("staged-remove", [staged_remove_style, human_staged_remove_style])
}

///|
fn shell_toggle_class() -> String {
  luna_class("shell-toggle", [shell_toggle_style])
}

///|
fn allow_shell_class() -> String {
  luna_class("allow-shell", [allow_shell_style])
}

///|
fn shell_label_class() -> String {
  luna_class("shell-label", [shell_label_style])
}

///|
/// The Run-commands consent hint: `hint shell-needed` while an attached source lacks consent,
/// plain `hint` otherwise.
fn shell_hint_class(blocked : Bool) -> String {
  let markers = if blocked { "hint shell-needed" } else { "hint" }
  luna_class(markers, [hint_style, shell_needed_style.when(blocked)])
}

///|
fn files_toggle_class() -> String {
  luna_class("files-toggle", [files_toggle_style])
}

///|
fn detail_actions_class() -> String {
  luna_class("detail-actions", [detail_actions_style])
}

///|
fn new_source_label_class() -> String {
  luna_class("new-source-label", [new_source_label_style])
}

///|
fn new_repo_url_class() -> String {
  luna_class("new-repo-url", [new_repo_url_style])
}

///|
fn new_repo_ref_class() -> String {
  luna_class("new-repo-ref", [new_repo_ref_style])
}

///|
fn new_project_class() -> String {
  luna_class("new-project", [new_project_style])
}

///|
fn project_field_class() -> String {
  luna_class("project-field", [project_field_style])
}

///|
fn project_instructions_input_class() -> String {
  luna_class("project-field project-instructions-input", [
    project_field_style, project_instructions_input_style,
  ])
}

///|
fn new_source_row_class(markers : String) -> String {
  luna_class(markers, [new_source_row_style])
}

///|
fn new_source_hint_class() -> String {
  luna_class("hint new-source-hint", [hint_style, new_source_hint_style])
}

///|
fn push_input_class() -> String {
  luna_class("push-input", [push_input_style])
}

///|
fn files_view_class() -> String {
  luna_class("files-view", [files_view_style])
}

///|
fn projects_view_class() -> String {
  luna_class("files-view projects-view", [files_view_style])
}

///|
fn files_head_class() -> String {
  luna_class("files-head", [files_head_style])
}

///|
fn files_actions_class() -> String {
  luna_class("files-actions", [files_actions_style])
}

///|
fn files_tabs_class() -> String {
  luna_class("files-tabs", [files_tabs_style])
}

///|
fn files_tab_class(active : Bool) -> String {
  let markers = if active { "files-tab active" } else { "files-tab" }
  luna_class(markers, [files_tab_style, files_tab_active_style.when(active)])
}

///|
fn files_body_class() -> String {
  luna_class("files-body", [files_body_style])
}

///|
fn file_list_class() -> String {
  luna_class("file-list", [file_list_style])
}

///|
fn source_row_class(is_git : Bool) -> String {
  let markers = if is_git { "source-row source-git" } else { "source-row" }
  luna_class(markers, [row_card_style, source_git_style.when(is_git)])
}

///|
fn human_file_row_class() -> String {
  luna_class("source-row human-file", [row_card_style])
}

///|
fn tree_entry_class(is_dir : Bool, selected : Bool) -> String {
  let markers = if is_dir {
    "tree-entry tree-dir"
  } else if selected {
    "tree-entry tree-file selected"
  } else {
    "tree-entry tree-file"
  }
  luna_class(markers, [
    row_card_style,
    tree_dir_style.when(is_dir),
    tree_file_style.when(!is_dir),
    tree_file_selected_style.when(selected),
  ])
}

///|
fn artifact_card_class() -> String {
  luna_class("artifact-card", [row_card_style, artifact_card_style])
}

///|
fn file_main_class() -> String {
  luna_class("file-main", [file_main_style])
}

///|
fn file_name_class() -> String {
  luna_class("file-name", [file_name_style])
}

///|
fn tree_dir_file_name_class() -> String {
  luna_class("file-name", [file_name_style, tree_dir_file_name_style])
}

///|
fn file_meta_class() -> String {
  luna_class("file-meta", [file_meta_style])
}

///|
fn git_url_meta_class() -> String {
  luna_class("file-meta git-url", [file_meta_style, git_meta_style])
}

///|
fn git_ref_meta_class() -> String {
  luna_class("file-meta git-ref", [file_meta_style])
}

///|
fn git_commit_meta_class() -> String {
  luna_class("file-meta git-commit", [
    file_meta_style, git_meta_style, git_commit_style,
  ])
}

///|
fn human_file_meta_class() -> String {
  luna_class("file-meta", [file_meta_style, human_file_meta_style])
}

///|
fn artifact_meta_class() -> String {
  luna_class("file-meta", [file_meta_style, artifact_meta_style])
}

///|
fn file_kind_class() -> String {
  luna_class("file-kind", [file_kind_style])
}

///|
fn push_button_class() -> String {
  luna_class("download push", [download_button_style])
}

///|
fn workspace_meta_class() -> String {
  luna_class("workspace-meta", [workspace_meta_style])
}

///|
fn pill_class() -> String {
  luna_class("pill", [pill_style])
}

///|
fn preview_class() -> String {
  luna_class("preview", [preview_style])
}

///|
fn preview_head_class() -> String {
  luna_class("preview-head", [preview_head_style])
}

///|
fn preview_title_class() -> String {
  luna_class("preview-title", [preview_title_style])
}

///|
fn preview_text_class() -> String {
  luna_class("preview-text", [preview_text_style])
}

///|
fn preview_image_class() -> String {
  luna_class("preview-image", [preview_image_style])
}

///|
fn preview_hint_class() -> String {
  luna_class("hint preview-message", [hint_style, preview_message_style])
}

///|
fn preview_notice_class() -> String {
  luna_class("notice preview-message", [notice_style, preview_message_style])
}

///|
fn preview_actions_class() -> String {
  luna_class("preview-actions", [preview_actions_style])
}

///|
fn artifact_list_class() -> String {
  luna_class("artifact-list", [artifact_list_style])
}

///|
fn artifact_head_class() -> String {
  luna_class("artifact-head", [artifact_head_style])
}

///|
fn artifact_title_class() -> String {
  luna_class("artifact-title", [artifact_title_style])
}

///|
fn artifact_from_class() -> String {
  luna_class("artifact-from", [artifact_from_style])
}

///|
fn artifact_actions_class() -> String {
  luna_class("artifact-actions", [artifact_actions_style])
}

///|
fn diff_text_class() -> String {
  luna_class("diff-text", [diff_text_style])
}

///|
fn human_attach_class() -> String {
  luna_class("human-attach", [human_attach_style])
}

///|
fn human_file_input_class() -> String {
  luna_class("human-file-input", [human_file_input_style])
}

///|
fn human_zone_class() -> String {
  luna_class("human-zone", [human_zone_style])
}

///|
fn human_file_list_class() -> String {
  luna_class("human-file-list", [human_file_list_style])
}

///|
fn human_staged_actions_class() -> String {
  luna_class("human-staged-actions", [human_staged_actions_style])
}

///|
fn human_retry_class() -> String {
  luna_class("human-retry", [human_retry_style])
}

///|
fn files_git_actions_class() -> String {
  luna_class("files-git-actions", [files_git_actions_style])
}

///|
fn project_list_class() -> String {
  luna_class("project-list", [project_list_style])
}

///|
fn project_card_class() -> String {
  luna_class("project-card", [project_card_style])
}

///|
fn project_head_class() -> String {
  luna_class("project-head", [project_head_style])
}

///|
fn project_name_class() -> String {
  luna_class("project-name", [project_name_style])
}

///|
fn project_ref_class() -> String {
  luna_class("project-ref", [project_ref_style])
}

///|
fn project_url_class() -> String {
  luna_class("file-meta project-url", [file_meta_style, project_url_style])
}

///|
fn project_instructions_class() -> String {
  luna_class("project-instructions", [project_instructions_style])
}

///|
fn project_times_class() -> String {
  luna_class("project-times", [project_times_style])
}

///|
fn project_actions_class() -> String {
  luna_class("project-actions", [project_actions_style])
}

///|
fn project_form_class() -> String {
  luna_class("project-form", [project_form_style])
}

///|
fn project_form_title_class() -> String {
  luna_class("project-form-title", [project_form_title_style])
}

///|
fn project_form_actions_class() -> String {
  luna_class("project-form-actions", [project_form_actions_style])
}

///|
fn project_form_hint_class() -> String {
  luna_class("hint", [hint_style, project_form_hint_style])
}

///|
fn meta_project_tag_class() -> String {
  luna_class("meta project-tag", [meta_style, project_tag_style])
}

///|
fn project_link_class() -> String {
  luna_class("project-link", [project_link_style])
}
