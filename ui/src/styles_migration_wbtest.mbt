///|
/// White-box tests for the full Luna CSS migration: the generated sheet is deterministic and
/// atomic, carries every declaration from the old hand-written view stylesheet, every helper
/// keeps its marker classes first and appends only wired atomic classes, and the state/variant
/// helpers pick the right atoms. The served static index.html base layer and the DOM wiring are
/// covered by `ui/test/wire.test.mjs`.
///
/// White-box because the style values, the helper functions and `luna_css` are package-private;
/// no DOM or `@js` is touched, so this suite runs offline.

///|
/// Whether any atom of `class_name` (excluding marker tokens) has the exact declaration `decl`
/// in the sheet (base, pseudo, or media wrapped; `.token{decl}` is a substring in all cases).
fn wb_atom_has(
  css : String,
  class_name : String,
  markers : Array[String],
  decl : String,
) -> Bool {
  for token in wb_class_tokens(class_name) {
    if !markers.contains(token) && css.contains("." + token + "{" + decl + "}") {
      return true
    }
  }
  false
}

///|
/// Whether any atom of `class_name` has `decl` under the pseudo selector `pseudo`
/// (e.g. `:hover`).
fn wb_atom_has_pseudo(
  css : String,
  class_name : String,
  markers : Array[String],
  pseudo : String,
  decl : String,
) -> Bool {
  for token in wb_class_tokens(class_name) {
    if !markers.contains(token) &&
      css.contains("." + token + pseudo + "{" + decl + "}") {
      return true
    }
  }
  false
}

///|
/// All migrated declarations from the old `ui/site/index.html` view stylesheet (every
/// declaration outside the retained `:root` / reset / `#app` / focus / selection base layer),
/// deduplicated. The sheet must carry every one of them; the static base layer is asserted
/// separately in `ui/test/wire.test.mjs`.
fn wb_migrated_declaration_manifest() -> Array[String] {
  [
    "display:grid", "grid-template-columns:320px minmax(0,1fr)", "height:100%", "background:var(--panel)",
    "border-right:1px solid var(--border)", "padding:18px 14px", "display:flex",
    "flex-direction:column", "gap:12px", "overflow:auto", "min-width:0", "scrollbar-gutter:stable",
    "align-items:baseline", "gap:8px", "padding:0 2px", "font-size:15px", "font-weight:650",
    "letter-spacing:.01em", "margin:0", "font-size:11.5px", "color:var(--muted)",
    "background:var(--panel-2)", "border:1px solid var(--border)", "padding:0 7px",
    "border-radius:999px", "gap:6px", "font-size:12.5px", "padding:10px 4px", "line-height:1.5",
    "padding:10px 11px", "border:1px solid transparent", "border-radius:10px", "background:transparent",
    "cursor:pointer", "border-color:var(--border)", "background:var(--accent-soft)",
    "border-color:#2c4f7d", "display:-webkit-box", "-webkit-line-clamp:2", "-webkit-box-orient:vertical",
    "overflow:hidden", "color:var(--text)", "font-size:13px", "font-weight:550",
    "line-height:1.4", "overflow-wrap:anywhere", "align-items:center", "flex-wrap:wrap",
    "margin-top:7px", "font-family:var(--mono)", "font-size:10.5px", "max-width:150px",
    "text-overflow:ellipsis", "white-space:nowrap", "padding:1px 7px", "color:var(--ok)",
    "background:var(--ok-bg)", "border-color:#1f3d2a", "color:var(--accent-strong)",
    "background:#16243a", "border-color:#24395a", "color:var(--danger)", "background:var(--danger-bg)",
    "border-color:var(--danger-border)", "color:var(--warn)", "border-color:var(--border-strong)",
    "font-size:11px", "display:none", "width:100%", "padding:9px 12px", "border-radius:8px",
    "border:1px solid #2c4f7d", "color:#cfe3ff", "font-weight:600", "background:#193052",
    "border-color:#3b6399", "padding:10px", "min-height:78px", "resize:vertical",
    "padding:9px 10px", "background:var(--bg)", "border:1px solid var(--border-strong)",
    "line-height:1.45", "color:var(--faint)", "padding:8px 13px", "background:#1b3557",
    "border:1px solid #30598e", "color:#d6e7ff", "background:#21446f", "border-color:#3d6da9",
    "padding:8px 12px", "color:var(--text-soft)", "background:var(--panel-3)", "background:none",
    "border:none", "padding:0", "text-align:left", "margin-top:auto", "align-self:flex-start",
    "text-decoration:underline", "min-height:0", "padding:18px 22px", "gap:10px",
    "border:1px solid var(--danger-border)", "flex:1", "padding-right:4px", "align-items:flex-start",
    "justify-content:space-between", "padding:0 0 10px", "border-bottom:1px solid var(--border)",
    "margin-bottom:10px", "font-size:20px", "line-height:1.3", "margin:4px 0 0",
    "flex:none", "margin:0 0 10px", "font-size:12px", "margin:0 0 8px", "display:inline-block",
    "border-radius:6px", "padding:5px 8px", "line-height:1.55", "padding:10px 12px",
    "white-space:pre-wrap", "text-transform:uppercase", "letter-spacing:.08em", "margin:14px 0 4px",
    "padding:6px 0", "border-bottom:none", "border-radius:9px", "margin:10px 0",
    "margin:0 0 4px", "margin:6px 0 0", "border-bottom-color:#3a1d24", "color:#f0c6c6",
    "margin-top:6px", "grid-template-columns:34px 76px minmax(0,1fr)", "padding:8px 0",
    "align-items:start", "text-align:right", "padding-top:2px", "letter-spacing:.03em",
    "padding-top:1px", "color:var(--accent)", "color:#c9a0ff", "color:#7fd1dc", "margin:14px 0",
    "margin-left:auto", "padding:12px 14px", "margin-bottom:6px", "font-size:13.5px",
    "gap:6px 12px", "margin:0 0 6px", "margin-top:8px", "border-top:1px solid var(--border)",
    "padding-top:8px", "user-select:none", "margin:8px 0 0", "padding:6px 10px",
    "background:#202838", "max-width:100%", "gap:4px", "border-radius:7px", "padding:2px 7px",
    "opacity:.4", "accent-color:var(--accent)", "padding:7px 11px", "opacity:.45",
    "padding:7px 12px", "border-radius:8px 8px 0 0", "margin:8px 0", "padding:7px 9px",
    "border-color:transparent", "padding-top:4px", "padding-bottom:4px", "gap:2px",
    "font-size:10px", "letter-spacing:.06em", "padding:4px 9px", "margin:8px 0 6px",
    "padding:1px 8px", "margin-top:14px", "max-height:420px", "min-height:80px",
    "display:block", "margin-top:10px", "flex-basis:100%", "min-height:120px", "white-space:pre",
    "overflow-wrap:normal", "padding:9px 11px", "cursor:default", "position:absolute",
    "width:1px", "height:1px", "opacity:0", "pointer-events:none", "margin-top:2px",
    "margin-left:0", "letter-spacing:.05em", "padding:8px 9px", "flex:1 1 170px",
    "flex:1 1 110px", "flex:1 1 180px", "min-width:150px", "max-width:260px", "opacity:.5",
    "margin:0 0 14px", "margin:2px 0 0", "gap:7px", "padding:12px", "max-width:640px",
    "min-height:70px", "padding:2px 8px", "align-items:stretch", "padding:9px 15px",
    "border-color:#30598e", "background:#371b20", "border-color:#733342", "opacity:.42",
    "background:#5a2530", "border-color:#a04451", "color:#fff", "max-width:560px",
    "margin:10vh auto 0", "padding:26px 28px", "border-radius:14px", "box-shadow:0 12px 40px rgba(0,0,0,.28)",
    "font-size:19px", "grid-template-columns:1fr", "grid-template-rows:minmax(170px,38vh) minmax(0,1fr)",
    "border-right:0", "padding:14px 12px", "padding:14px", "font-size:18px", "grid-template-columns:30px 64px minmax(0,1fr)",
    "max-width:none", "margin:7vh 12px 0", "padding:20px",
    // P2 host-bridge panels (Open a folder… summary / Save to folder… panel): the rules that
    // moved from the P2 block in index.html into bridge_styles.mbt.
     "max-height:120px", "max-height:220px", "background:#241e12", "border:1px solid #5a4a29",
    "min-height:18px", "gap:3px", "padding:4px 5px", "padding:11px 12px", "flex:1 1 auto",
  ]
}

///|
test "migration: sheet is deterministic, atomic and carries the full old-CSS declaration manifest" {
  let first = luna_css()
  assert_true(first.length() > 0)
  assert_eq(luna_css(), first)
  assert_eq(luna_css(), first)
  assert_eq(@css.stylesheet(luna_styles()), first)
  // Resolving every helper must not mutate the sheet.
  let _ = app_class()
  let _ = files_view_class()
  let _ = proposal_grant_class()
  let _ = tree_entry_class(false, true)
  let _ = tool_visibility_class("shared")
  assert_eq(luna_css(), first)
  // No legacy generation artefacts and no marker/selector remnants: every rule is atomic.
  assert_false(first.contains("[object"))
  assert_false(first.contains("undefined"))
  for
    marker_selector in [
      ".session", ".status", ".hint", ".notice", ".count", ".create", ".delete",
      ".cancel", ".stop", ".send", ".new", ".tools-toggle", ".link", ".auth", ".detail",
      ".pane", ".timeline", ".ev", ".seq", ".kind", ".tool", ".say", ".files-", ".file-",
      ".tree-", ".project-", ".proposal-", ".human-", ".attach-", ".staged-", ".preview",
      ".diff-", ".push-", ".download", ".workspace-", ".artifact-", ".source-", ".shell-",
      ".form-", ".row", ".list", ".app", ".empty", ".pill", ".summary", ".failure",
      ".subtasks", ".connection", ".endpoint", ".meta", ".git-", ".new-", ".connect",
      ".snapshot-", ".save-", ".open-folder", ".bridge-",
    ] {
    assert_false(first.contains(marker_selector))
  }
  // Pseudo/media/state rules are generated.
  for
    needle in [
      "@media(max-width:900px){", "@media(max-width:520px){", ":hover{", ":hover:not(:disabled){",
      ":focus-visible{", ":disabled{", "::placeholder{", ":empty{", ":last-child{",
    ] {
    assert_true(first.contains(needle))
  }
  // Full declaration manifest: every declaration from the old view stylesheet is present.
  let missing : Array[String] = []
  for needle in wb_migrated_declaration_manifest() {
    if !first.contains(needle) {
      missing.push(needle)
    }
  }
  assert_eq(missing.join(", "), "")
  // The retained page base declarations did not leak into the generated sheet.
  for
    base_only in [
      "box-sizing:border-box", "--bg:#0b0e14", "color-scheme:dark", "font:14px/1.5 ui-sans-serif",
      "-webkit-font-smoothing:antialiased", "outline:2px solid var(--accent)", "outline-offset:2px",
      "list-style:none", "height:100dvh", "font:inherit", "color:inherit",
    ] {
    assert_false(first.contains(base_only))
  }
}

///|
test "migration: shared and shell helpers keep markers first and wire every atom" {
  let css = luna_css()
  let cases : Array[(String, Array[String])] = [
    (hint_class(), ["hint"]),
    (view_hint_class(), ["hint"]),
    (notice_class(false), ["notice"]),
    (notice_class(true), ["notice", "ok"]),
    (count_class(), ["count"]),
    (session_ref_class(), ["session-ref"]),
    (meta_class(), ["meta"]),
    (pane_head_title_class(), []),
    (create_button_class(), ["create"]),
    (connect_button_class(), ["connect"]),
    (cancel_button_class(), ["cancel"]),
    (delete_button_class(), ["delete"]),
    (send_button_class(), ["send"]),
    (stop_button_class(), ["stop"]),
    (download_button_class(), ["download"]),
    (app_class(), ["app"]),
    (session_list_class(), ["list"]),
    (list_head_class(), ["list-head"]),
    (list_title_class(), []),
    (sessions_list_class(), []),
    (empty_class(), ["empty"]),
    (session_row_class(false), ["session"]),
    (session_row_class(true), ["session", "selected"]),
    (session_title_class(), ["session-title"]),
    (session_task_class(), ["task"]),
    (session_meta_class(), ["session-meta"]),
    (session_id_class(), ["id"]),
    (session_turns_class(), ["turns"]),
    (session_cost_class(), ["cost"]),
    (session_status_class("running"), ["status", "status-running"]),
    (session_status_class("launching"), ["status", "status-running"]),
    (session_status_class("done"), ["status", "status-done"]),
    (session_status_class("exited"), ["status", "status-done"]),
    (session_status_class("failed"), ["status", "status-failed"]),
    (session_status_class("stopped"), ["status", "status-stopped"]),
    (session_status_class("else"), ["status", "status-unknown"]),
    (new_zone_class(), ["new-zone"]),
    (new_button_class(), ["new"]),
    (new_form_class(), ["new-form"]),
    (new_task_class(), ["new-task"]),
    (new_model_class(), ["new-model"]),
    (new_actions_class(), ["new-actions"]),
    (form_hint_class(), ["hint", "form-hint"]),
    (link_class(), ["link"]),
    (tools_toggle_class(false), ["tools-toggle"]),
    (tools_toggle_class(true), ["tools-toggle"]),
    (projects_toggle_class(false), ["tools-toggle", "projects-toggle"]),
    (projects_toggle_class(true), ["tools-toggle", "projects-toggle"]),
    (proposals_toggle_class(false), ["tools-toggle", "proposals-toggle"]),
    (proposals_toggle_class(true), ["tools-toggle", "proposals-toggle"]),
    (auth_class(), ["auth"]),
    (auth_title_class(), []),
    (auth_hint_class(), ["hint"]),
    (row_class(), ["row"]),
    (token_input_class(), ["token-input"]),
    (auth_notice_class(), ["notice"]),
    (detail_host_class(), ["detail-host"]),
    (connection_class(), ["connection"]),
    (pane_class(), ["pane"]),
    (detail_head_class(), ["detail-head"]),
    (detail_title_class(), ["detail-title"]),
    (detail_head_title_class(), []),
    (detail_delete_class(false), ["delete"]),
    (detail_delete_class(true), ["delete", "armed"]),
    (meta_endpoint_class(), ["meta", "endpoint"]),
    (summary_class(), ["summary"]),
    (subtasks_label_class(), ["subtasks-label"]),
    (subtasks_list_class(), ["subtasks"]),
    (
      diagnostics_list_class("containers"),
      ["subtasks", "diagnostics-containers"],
    ),
    (diagnostics_list_class("events"), ["subtasks", "diagnostics-events"]),
    (subtask_class(), ["subtask"]),
    (failure_subtask_class(), ["subtask", "diagnostic"]),
    (failure_class(), ["failure"]),
    (failure_head_class(), ["notice", "failure-head"]),
    (failure_hint_class(), ["hint"]),
    (timeline_class(), []),
    (timeline_row_class("model"), ["ev", "k-model"]),
    (timeline_row_class("tool"), ["ev", "k-tool"]),
    (timeline_row_class("human"), ["ev", "k-human"]),
    (timeline_row_class("status"), ["ev", "k-status"]),
    (timeline_row_class("task"), ["ev", "k-task"]),
    (timeline_row_class("done"), ["ev", "k-done"]),
    (timeline_row_class("system"), ["ev", "k-system"]),
    (timeline_row_class("unknown"), ["ev", "k-unknown"]),
    (timeline_seq_class(), ["seq"]),
    (timeline_kind_class("model"), ["kind"]),
    (timeline_kind_class("tool"), ["kind"]),
    (timeline_kind_class("human"), ["kind"]),
    (timeline_kind_class("status"), ["kind"]),
    (timeline_kind_class("task"), ["kind"]),
    (timeline_kind_class("done"), ["kind"]),
    (timeline_kind_class("system"), ["kind"]),
    (timeline_kind_class("unknown"), ["kind"]),
    (timeline_detail_class("model"), ["detail"]),
    (timeline_detail_class("tool"), ["detail"]),
    (timeline_detail_class("system"), ["detail"]),
    (tools_view_class(), ["tools-view"]),
    (tools_head_class(), ["tools-head"]),
    (tools_head_cancel_class(), ["cancel"]),
    (tools_list_class(), ["tools"]),
    (tool_card_class(), ["tool"]),
    (tool_head_class(), ["tool-head"]),
    (tool_name_class(), ["tool-name"]),
    (tool_version_class(), ["tool-version"]),
    (
      tool_visibility_class("shared"),
      ["tool-visibility", "tool-visibility-shared"],
    ),
    (
      tool_visibility_class("session"),
      ["tool-visibility", "tool-visibility-session"],
    ),
    (
      tool_visibility_class("other"),
      ["tool-visibility", "tool-visibility-other"],
    ),
    (tool_description_class(), ["tool-description"]),
    (tool_server_class(), ["tool-server"]),
    (tool_digests_class(), ["tool-digests"]),
    (tool_digest_class(), ["tool-digest"]),
    (tool_permissions_class(), ["tool-permissions"]),
    (tool_allowlist_class(), ["tool-allowlist"]),
    (tool_schema_class(), ["tool-schema"]),
    (tool_schema_summary_class(), []),
    (tool_schema_json_class(), ["tool-schema-json"]),
    (say_class(), ["say"]),
    (say_input_class(), ["say-input"]),
  ]
  let failures : Array[String] = []
  for pair in cases {
    let (class_name, markers) = pair
    if !wb_check_helper(class_name, markers, css) {
      failures.push(class_name)
    }
  }
  assert_eq(failures.join(" | "), "")
}

///|
test "migration: files/Projects/git helpers keep markers first and wire every atom" {
  let css = luna_css()
  let cases : Array[(String, Array[String])] = [
    (attach_row_class(), ["attach-row"]),
    (attach_button_class(), ["attach-button"]),
    (new_files_class(), ["new-files"]),
    (attach_hint_class(), ["attach-hint"]),
    (staged_files_class(), ["staged-files"]),
    (staged_row_class("ready"), ["staged-file", "state-ready"]),
    (staged_row_class("uploading"), ["staged-file", "state-uploading"]),
    (staged_row_class("uploaded"), ["staged-file", "state-uploaded"]),
    (staged_row_class("failed"), ["staged-file", "state-failed"]),
    (
      human_staged_row_class("failed"),
      ["staged-file", "human-staged", "state-failed"],
    ),
    (staged_name_class(), ["staged-name"]),
    (staged_size_class(), ["staged-size"]),
    (staged_state_class("ready"), ["staged-state"]),
    (staged_state_class("uploading"), ["staged-state"]),
    (staged_state_class("uploaded"), ["staged-state"]),
    (staged_state_class("failed"), ["staged-state"]),
    (staged_remove_class(), ["staged-remove"]),
    (human_staged_remove_class(), ["staged-remove"]),
    (shell_toggle_class(), ["shell-toggle"]),
    (allow_shell_class(), ["allow-shell"]),
    (shell_label_class(), ["shell-label"]),
    (shell_hint_class(false), ["hint"]),
    (shell_hint_class(true), ["hint", "shell-needed"]),
    (files_toggle_class(), ["files-toggle"]),
    (detail_actions_class(), ["detail-actions"]),
    (new_source_label_class(), ["new-source-label"]),
    (new_repo_url_class(), ["new-repo-url"]),
    (new_repo_ref_class(), ["new-repo-ref"]),
    (new_project_class(), ["new-project"]),
    (project_field_class(), ["project-field"]),
    (
      project_instructions_input_class(),
      ["project-field", "project-instructions-input"],
    ),
    (new_source_row_class("new-repo-row"), ["new-repo-row"]),
    (new_source_row_class("new-project-row"), ["new-project-row"]),
    (new_source_hint_class(), ["hint", "new-source-hint"]),
    (push_input_class(), ["push-input"]),
    (files_view_class(), ["files-view"]),
    (projects_view_class(), ["files-view", "projects-view"]),
    (files_head_class(), ["files-head"]),
    (files_actions_class(), ["files-actions"]),
    (files_tabs_class(), ["files-tabs"]),
    (files_tab_class(false), ["files-tab"]),
    (files_tab_class(true), ["files-tab", "active"]),
    (files_body_class(), ["files-body"]),
    (file_list_class(), ["file-list"]),
    (source_row_class(false), ["source-row"]),
    (source_row_class(true), ["source-row", "source-git"]),
    (human_file_row_class(), ["source-row", "human-file"]),
    (tree_entry_class(true, false), ["tree-entry", "tree-dir"]),
    (tree_entry_class(false, false), ["tree-entry", "tree-file"]),
    (tree_entry_class(false, true), ["tree-entry", "tree-file", "selected"]),
    (artifact_card_class(), ["artifact-card"]),
    (file_main_class(), ["file-main"]),
    (file_name_class(), ["file-name"]),
    (tree_dir_file_name_class(), ["file-name"]),
    (file_meta_class(), ["file-meta"]),
    (git_url_meta_class(), ["file-meta", "git-url"]),
    (git_ref_meta_class(), ["file-meta", "git-ref"]),
    (git_commit_meta_class(), ["file-meta", "git-commit"]),
    (human_file_meta_class(), ["file-meta"]),
    (artifact_meta_class(), ["file-meta"]),
    (file_kind_class(), ["file-kind"]),
    (push_button_class(), ["download", "push"]),
    (workspace_meta_class(), ["workspace-meta"]),
    (pill_class(), ["pill"]),
    (preview_class(), ["preview"]),
    (preview_head_class(), ["preview-head"]),
    (preview_title_class(), ["preview-title"]),
    (preview_text_class(), ["preview-text"]),
    (preview_image_class(), ["preview-image"]),
    (preview_hint_class(), ["hint", "preview-message"]),
    (preview_notice_class(), ["notice", "preview-message"]),
    (preview_actions_class(), ["preview-actions"]),
    (artifact_list_class(), ["artifact-list"]),
    (artifact_head_class(), ["artifact-head"]),
    (artifact_title_class(), ["artifact-title"]),
    (artifact_from_class(), ["artifact-from"]),
    (artifact_actions_class(), ["artifact-actions"]),
    (diff_text_class(), ["diff-text"]),
    (human_attach_class(), ["human-attach"]),
    (human_file_input_class(), ["human-file-input"]),
    (human_zone_class(), ["human-zone"]),
    (human_file_list_class(), ["human-file-list"]),
    (human_staged_actions_class(), ["human-staged-actions"]),
    (human_retry_class(), ["human-retry"]),
    (files_git_actions_class(), ["files-git-actions"]),
    (project_list_class(), ["project-list"]),
    (project_card_class(), ["project-card"]),
    (project_head_class(), ["project-head"]),
    (project_name_class(), ["project-name"]),
    (project_ref_class(), ["project-ref"]),
    (project_url_class(), ["file-meta", "project-url"]),
    (project_instructions_class(), ["project-instructions"]),
    (project_times_class(), ["project-times"]),
    (project_actions_class(), ["project-actions"]),
    (project_form_class(), ["project-form"]),
    (project_form_title_class(), ["project-form-title"]),
    (project_form_actions_class(), ["project-form-actions"]),
    (project_form_hint_class(), ["hint"]),
    (meta_project_tag_class(), ["meta", "project-tag"]),
    (project_link_class(), ["project-link"]),
    // P2 host-bridge panels (bridge_styles.mbt).
    (open_folder_button_class(), ["attach-button", "open-folder"]),
    (snapshot_panel_class(), ["snapshot-panel"]),
    (snapshot_head_class(), ["snapshot-head"]),
    (snapshot_name_class(), ["snapshot-name"]),
    (snapshot_summary_class(), ["snapshot-summary"]),
    (snapshot_skipped_class(), ["snapshot-skipped"]),
    (snapshot_skipped_item_class(), []),
    (snapshot_actions_class(), ["snapshot-actions"]),
    (panel_hint_class(), ["hint"]),
    (snapshot_confirm_class(), ["create"]),
    (snapshot_cancel_class(), ["cancel"]),
    (files_save_folder_class(), ["cancel", "files-save-folder"]),
    (save_folder_panel_class(), ["save-folder-panel"]),
    (save_panel_head_class(), ["save-panel-head"]),
    (save_panel_title_class(), ["save-panel-title"]),
    (save_panel_actions_class(), ["save-panel-actions"]),
    (save_candidates_class(), ["save-candidates"]),
    (save_candidate_class(false), ["save-candidate"]),
    (save_candidate_class(true), ["save-candidate", "selected"]),
    (save_check_class(), ["save-check"]),
    (save_candidate_label_class(), ["save-candidate-label"]),
    (save_candidate_path_class(), ["save-candidate-path"]),
    (save_dest_row_class(), ["save-dest-row"]),
    (save_destination_class(), ["save-destination"]),
    (save_warning_class(), ["save-warning"]),
    (save_actions_class(), ["save-actions"]),
    (save_action_create_class(), ["create"]),
    (save_action_cancel_class(), ["cancel"]),
  ]
  let failures : Array[String] = []
  for pair in cases {
    let (class_name, markers) = pair
    if !wb_check_helper(class_name, markers, css) {
      failures.push(class_name)
    }
  }
  assert_eq(failures.join(" | "), "")
}

///|
test "migration: Proposals helpers keep markers first and wire every atom" {
  let css = luna_css()
  let cases : Array[(String, Array[String])] = [
    (proposal_view_class(), ["proposals-view"]),
    (proposal_hint_class(), ["hint"]),
    (proposal_notice_class(), ["notice"]),
    (proposal_list_class(), ["proposal-list"]),
    (proposal_head_class(), ["proposal-head"]),
    (proposal_name_class(), ["proposal-name"]),
    (proposal_version_class(), ["proposal-version"]),
    (proposal_card_class("pending"), ["proposal-card", "proposal-card-pending"]),
    (proposal_card_class("active"), ["proposal-card", "proposal-card-active"]),
    (
      proposal_card_class("rejected"),
      ["proposal-card", "proposal-card-rejected"],
    ),
    (proposal_card_class("revoked"), ["proposal-card", "proposal-card-revoked"]),
    (
      proposal_status_class("pending"),
      ["proposal-status", "proposal-status-pending"],
    ),
    (
      proposal_status_class("active"),
      ["proposal-status", "proposal-status-active"],
    ),
    (
      proposal_status_class("rejected"),
      ["proposal-status", "proposal-status-rejected"],
    ),
    (
      proposal_status_class("revoked"),
      ["proposal-status", "proposal-status-revoked"],
    ),
    (proposal_description_class(), ["proposal-description"]),
    (proposal_facts_class(), ["proposal-facts"]),
    (proposal_fact_class(), ["proposal-fact"]),
    (
      proposal_permissions_line_class(),
      ["proposal-fact", "proposal-permissions-line"],
    ),
    (proposal_permissions_class(), ["proposal-permissions"]),
    (proposal_scope_row_class(), ["proposal-scope-row"]),
    (proposal_label_class(), ["proposal-label"]),
    (proposal_scope_class(), ["proposal-scope"]),
    (proposal_reason_class(), ["proposal-reason"]),
    (proposal_actions_class(), ["proposal-actions"]),
    (proposal_grant_class(), ["create", "proposal-grant"]),
    (proposal_reject_class(), ["delete", "proposal-reject"]),
    (proposal_revoke_class(), ["delete", "proposal-revoke"]),
    (proposal_served_class(true), ["proposal-served", "proposal-served-ok"]),
    (proposal_served_class(false), ["proposal-served", "proposal-served-warn"]),
  ]
  let failures : Array[String] = []
  for pair in cases {
    let (class_name, markers) = pair
    if !wb_check_helper(class_name, markers, css) {
      failures.push(class_name)
    }
  }
  assert_eq(failures.join(" | "), "")
}

///|
test "migration: state variants select the right atoms and drop the overridden group" {
  let css = luna_css()
  // Session row: selected replaces background/border groups and drops hover atoms.
  let plain = session_row_class(false)
  let selected = session_row_class(true)
  assert_true(plain != selected)
  assert_true(
    wb_atom_has(
      css,
      selected,
      ["session", "selected"],
      "background:var(--accent-soft)",
    ),
  )
  assert_false(
    wb_atom_has(css, plain, ["session"], "background:var(--accent-soft)"),
  )
  assert_true(wb_atom_has(css, plain, ["session"], "background:transparent"))
  assert_true(
    wb_atom_has_pseudo(
      css,
      plain,
      ["session"],
      ":hover",
      "background:var(--panel-2)",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      plain,
      ["session"],
      ":hover",
      "border-color:var(--border)",
    ),
  )
  assert_false(
    wb_atom_has_pseudo(
      css,
      selected,
      ["session", "selected"],
      ":hover",
      "background:var(--panel-2)",
    ),
  )
  assert_true(
    wb_atom_has(css, selected, ["session", "selected"], "border-color:#2c4f7d"),
  )

  // Status badge variants.
  let running = session_status_class("running")
  let done = session_status_class("done")
  let failed = session_status_class("failed")
  let stopped = session_status_class("stopped")
  let unknown = session_status_class("else")
  assert_true(
    wb_atom_has(
      css,
      running,
      ["status", "status-running"],
      "background:var(--ok-bg)",
    ),
  )
  assert_true(
    wb_atom_has(css, done, ["status", "status-done"], "background:#16243a"),
  )
  assert_true(
    wb_atom_has(
      css,
      failed,
      ["status", "status-failed"],
      "background:var(--danger-bg)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      stopped,
      ["status", "status-stopped"],
      "background:var(--panel-2)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      stopped,
      ["status", "status-stopped"],
      "border-color:var(--border-strong)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      unknown,
      ["status", "status-unknown"],
      "color:var(--muted)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      running,
      ["status", "status-running"],
      "background:#16243a",
    ),
  )
  assert_false(
    wb_atom_has(css, done, ["status", "status-done"], "background:var(--ok-bg)"),
  )

  // Files tab active variant replaces the colour/background/border-colour groups.
  let tab = files_tab_class(false)
  let active = files_tab_class(true)
  assert_true(
    wb_atom_has(
      css,
      active,
      ["files-tab", "active"],
      "background:var(--panel-2)",
    ),
  )
  assert_true(
    wb_atom_has(css, active, ["files-tab", "active"], "color:#cfe3ff"),
  )
  assert_true(wb_atom_has(css, tab, ["files-tab"], "color:var(--muted)"))
  assert_true(
    wb_atom_has_pseudo(css, tab, ["files-tab"], ":hover", "color:var(--text)"),
  )
  assert_false(
    wb_atom_has_pseudo(
      css,
      active,
      ["files-tab", "active"],
      ":hover",
      "color:var(--text)",
    ),
  )
  assert_false(
    wb_atom_has(css, active, ["files-tab", "active"], "color:var(--muted)"),
  )

  // Workspace tree: dir vs file vs selected; hover/focus only on files.
  let dir = tree_entry_class(true, false)
  let file = tree_entry_class(false, false)
  let chosen = tree_entry_class(false, true)
  assert_true(
    wb_atom_has(css, dir, ["tree-entry", "tree-dir"], "padding-top:4px"),
  )
  assert_false(
    wb_atom_has(css, file, ["tree-entry", "tree-file"], "padding-top:4px"),
  )
  assert_true(
    wb_atom_has(css, file, ["tree-entry", "tree-file"], "cursor:pointer"),
  )
  assert_false(
    wb_atom_has(css, dir, ["tree-entry", "tree-dir"], "cursor:pointer"),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      file,
      ["tree-entry", "tree-file"],
      ":hover",
      "background:var(--panel-2)",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      file,
      ["tree-entry", "tree-file"],
      ":focus-visible",
      "border-color:var(--border-strong)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      chosen,
      ["tree-entry", "tree-file", "selected"],
      "background:var(--accent-soft)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      file,
      ["tree-entry", "tree-file"],
      "background:var(--accent-soft)",
    ),
  )
  assert_false(
    wb_atom_has_pseudo(
      css,
      chosen,
      ["tree-entry", "tree-file", "selected"],
      ":hover",
      "background:var(--panel-2)",
    ),
  )

  // Toggles: pressed replaces hover/background/colour; unpressed keeps the hover atoms.
  let toggle = tools_toggle_class(false)
  let pressed = tools_toggle_class(true)
  assert_true(
    wb_atom_has(css, pressed, ["tools-toggle"], "background:var(--accent-soft)"),
  )
  assert_true(
    wb_atom_has(css, pressed, ["tools-toggle"], "border-color:#2c4f7d"),
  )
  assert_true(wb_atom_has(css, pressed, ["tools-toggle"], "color:#cfe3ff"))
  assert_false(
    wb_atom_has_pseudo(
      css,
      pressed,
      ["tools-toggle"],
      ":hover",
      "background:var(--panel-3)",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      toggle,
      ["tools-toggle"],
      ":hover",
      "background:var(--panel-3)",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      toggle,
      ["tools-toggle"],
      ":hover",
      "color:var(--text)",
    ),
  )

  // Two-step Stop session: armed swaps the danger hover for the solid red pair; only the detail
  // delete carries flex:none (old `.detail-head .delete`).
  let deletePlain = delete_button_class()
  let detailPlain = detail_delete_class(false)
  let armed = detail_delete_class(true)
  assert_true(
    wb_atom_has(css, armed, ["delete", "armed"], "background:#5a2530"),
  )
  assert_true(
    wb_atom_has(css, armed, ["delete", "armed"], "border-color:#a04451"),
  )
  assert_true(wb_atom_has(css, armed, ["delete", "armed"], "color:#fff"))
  assert_false(wb_atom_has(css, deletePlain, ["delete"], "background:#5a2530"))
  assert_true(
    wb_atom_has_pseudo(
      css,
      deletePlain,
      ["delete"],
      ":hover",
      "background:var(--danger-bg)",
    ),
  )
  assert_false(
    wb_atom_has_pseudo(
      css,
      armed,
      ["delete", "armed"],
      ":hover",
      "background:var(--danger-bg)",
    ),
  )
  assert_false(wb_atom_has(css, deletePlain, ["delete"], "flex:none"))
  assert_true(wb_atom_has(css, detailPlain, ["delete"], "flex:none"))

  // Notice ok vs error, and the blocked shell-consent hint.
  let errNotice = notice_class(false)
  let okNotice = notice_class(true)
  assert_true(wb_atom_has(css, okNotice, ["notice", "ok"], "color:var(--ok)"))
  assert_false(
    wb_atom_has(css, okNotice, ["notice", "ok"], "color:var(--danger)"),
  )
  assert_true(wb_atom_has(css, errNotice, ["notice"], "color:var(--danger)"))
  assert_true(
    wb_atom_has(
      css,
      shell_hint_class(true),
      ["hint", "shell-needed"],
      "color:var(--warn)",
    ),
  )
  assert_false(
    wb_atom_has(css, shell_hint_class(false), ["hint"], "color:var(--warn)"),
  )

  // Staged chips: failed red, uploaded green, ready muted; only the human chip's Remove is
  // pulled back to margin-left:0 (old `.human-staged-actions .staged-remove`).
  assert_true(
    wb_atom_has(
      css,
      staged_state_class("failed"),
      ["staged-state"],
      "color:var(--danger)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      staged_state_class("uploaded"),
      ["staged-state"],
      "color:var(--ok)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      staged_state_class("ready"),
      ["staged-state"],
      "color:var(--ok)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      staged_state_class("ready"),
      ["staged-state"],
      "color:var(--danger)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      staged_remove_class(),
      ["staged-remove"],
      "margin-left:auto",
    ),
  )
  assert_false(
    wb_atom_has(css, staged_remove_class(), ["staged-remove"], "margin-left:0"),
  )
  assert_true(
    wb_atom_has(
      css,
      human_staged_remove_class(),
      ["staged-remove"],
      "margin-left:0",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      human_staged_remove_class(),
      ["staged-remove"],
      "margin-left:auto",
    ),
  )

  // Tool visibility variants.
  let shared = tool_visibility_class("shared")
  let sessionOnly = tool_visibility_class("session")
  let otherVis = tool_visibility_class("other")
  assert_true(
    wb_atom_has(
      css,
      shared,
      ["tool-visibility", "tool-visibility-shared"],
      "background:var(--ok-bg)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      shared,
      ["tool-visibility", "tool-visibility-shared"],
      "border-color:#1f3d2a",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      sessionOnly,
      ["tool-visibility", "tool-visibility-session"],
      "color:var(--warn)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      otherVis,
      ["tool-visibility", "tool-visibility-other"],
      "background:var(--ok-bg)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      otherVis,
      ["tool-visibility", "tool-visibility-other"],
      "color:var(--warn)",
    ),
  )

  // Timeline kind colours and monospace detail for model/tool only.
  assert_true(
    wb_atom_has(css, timeline_kind_class("model"), ["kind"], "color:var(--ok)"),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_kind_class("tool"),
      ["kind"],
      "color:var(--accent)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_kind_class("human"),
      ["kind"],
      "color:var(--warn)",
    ),
  )
  assert_true(
    wb_atom_has(css, timeline_kind_class("status"), ["kind"], "color:#c9a0ff"),
  )
  assert_true(
    wb_atom_has(css, timeline_kind_class("task"), ["kind"], "color:#7fd1dc"),
  )
  assert_true(
    wb_atom_has(css, timeline_kind_class("done"), ["kind"], "color:var(--ok)"),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_kind_class("system"),
      ["kind"],
      "color:var(--muted)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_kind_class("unknown"),
      ["kind"],
      "color:var(--faint)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_detail_class("model"),
      ["detail"],
      "font-family:var(--mono)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_detail_class("tool"),
      ["detail"],
      "font-size:12px",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      timeline_detail_class("system"),
      ["detail"],
      "font-family:var(--mono)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      timeline_detail_class("system"),
      ["detail"],
      "font-size:12.5px",
    ),
  )

  // Proposals variants keep their own selects; the shared Grant/Reject base/hover declarations
  // are atoms with the tighter 520 px padding.
  assert_true(
    wb_atom_has(
      css,
      proposal_card_class("pending"),
      ["proposal-card", "proposal-card-pending"],
      "border-left-color:var(--warn)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_card_class("active"),
      ["proposal-card", "proposal-card-active"],
      "border-left-color:var(--ok)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_card_class("rejected"),
      ["proposal-card", "proposal-card-rejected"],
      "border-left-color:var(--danger)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_card_class("revoked"),
      ["proposal-card", "proposal-card-revoked"],
      "border-left-color:var(--muted)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_served_class(true),
      ["proposal-served", "proposal-served-ok"],
      "color:var(--ok)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_served_class(false),
      ["proposal-served", "proposal-served-warn"],
      "color:var(--warn)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_grant_class(),
      ["create", "proposal-grant"],
      "background:#1b3557",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      proposal_grant_class(),
      ["create", "proposal-grant"],
      ":hover",
      "background:#21446f",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_grant_class(),
      ["create", "proposal-grant"],
      "padding:7px 12px",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_grant_class(),
      ["create", "proposal-grant"],
      "padding:7px 10px",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_reject_class(),
      ["delete", "proposal-reject"],
      "background:transparent",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      proposal_reject_class(),
      ["delete", "proposal-reject"],
      ":hover",
      "background:var(--danger-bg)",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_reject_class(),
      ["delete", "proposal-reject"],
      "padding:7px 10px",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      proposal_revoke_class(),
      ["delete", "proposal-revoke"],
      "padding:7px 10px",
    ),
  )
  // Proposals view h2/count/actions now come from the shared files-head helpers.
  assert_true(
    wb_atom_has(css, files_head_class(), ["files-head"], "flex-wrap:wrap"),
  )
  assert_true(wb_atom_has(css, pane_head_title_class(), [], "font-size:20px"))
  assert_true(
    wb_atom_has(
      css,
      files_actions_class(),
      ["files-actions"],
      "margin-left:auto",
    ),
  )
  assert_true(
    wb_atom_has(
      css,
      cancel_button_class(),
      ["cancel"],
      "background:transparent",
    ),
  )
  assert_true(
    wb_atom_has(css, tools_head_cancel_class(), ["cancel"], "margin-left:auto"),
  )
  assert_true(
    wb_atom_has(css, tools_head_cancel_class(), ["cancel"], "flex:none"),
  )

  // P2 bridge panels: a checked candidate swaps the hover/background group for accent-soft;
  // panel hints drop their margin; the Open a folder… button takes the shared attach-button
  // look with flex:none; the panel action buttons carry the 520 px fill atoms; and the save
  // panel's actions row takes the full width at 520 px.
  let candidatePlain = save_candidate_class(false)
  let candidateSelected = save_candidate_class(true)
  assert_true(
    wb_atom_has(
      css,
      candidateSelected,
      ["save-candidate", "selected"],
      "background:var(--accent-soft)",
    ),
  )
  assert_false(
    wb_atom_has(
      css,
      candidatePlain,
      ["save-candidate"],
      "background:var(--accent-soft)",
    ),
  )
  assert_true(
    wb_atom_has_pseudo(
      css,
      candidatePlain,
      ["save-candidate"],
      ":hover",
      "background:var(--panel-2)",
    ),
  )
  assert_true(wb_atom_has(css, panel_hint_class(), ["hint"], "margin:0"))
  assert_true(
    wb_atom_has(
      css,
      open_folder_button_class(),
      ["attach-button", "open-folder"],
      "flex:none",
    ),
  )
  assert_true(
    wb_atom_has(css, snapshot_confirm_class(), ["create"], "flex:1 1 auto"),
  )
  assert_true(
    wb_atom_has(css, save_action_create_class(), ["create"], "flex:1 1 auto"),
  )
  assert_true(
    wb_atom_has(css, save_action_cancel_class(), ["cancel"], "flex:1 1 auto"),
  )
  assert_true(
    wb_atom_has(
      css,
      save_panel_actions_class(),
      ["save-panel-actions"],
      "margin-left:0",
    ),
  )
  assert_true(
    wb_atom_has(css, save_actions_class(), ["save-actions"], "width:100%"),
  )
}

///|
test "migration: helpers are pure, stable and never emit empty or malformed tokens" {
  let before = luna_css()
  // Same inputs, same class strings across calls (no registration-order dependence).
  let outputs = [
    hint_class(),
    view_hint_class(),
    notice_class(true),
    count_class(),
    create_button_class(),
    delete_button_class(),
    app_class(),
    session_row_class(true),
    session_status_class("stopped"),
    detail_delete_class(true),
    tools_toggle_class(true),
    tool_visibility_class("shared"),
    timeline_kind_class("model"),
    timeline_detail_class("tool"),
    staged_state_class("failed"),
    tree_entry_class(false, true),
    files_tab_class(true),
    project_form_hint_class(),
    open_folder_button_class(),
    snapshot_panel_class(),
    save_candidate_class(true),
    save_warning_class(),
    save_action_create_class(),
    proposal_card_class("active"),
    proposal_status_class("pending"),
    proposal_grant_class(),
    proposal_reject_class(),
    proposal_revoke_class(),
    proposal_served_class(false),
  ]
  for class_name in outputs {
    assert_true(class_name.length() > 0)
    assert_false(class_name.contains("[object"))
    let tokens = wb_class_tokens(class_name)
    assert_true(tokens.length() > 0)
    // No empty tokens, no double spaces, no duplicates.
    assert_eq(class_name.split(" ").to_array().length(), tokens.length())
    let seen : Array[String] = []
    for token in tokens {
      assert_true(token.length() > 0)
      assert_false(seen.contains(token))
      seen.push(token)
    }
  }
  // Equal inputs give equal strings.
  assert_eq(session_row_class(true), session_row_class(true))
  assert_eq(tool_visibility_class("shared"), tool_visibility_class("shared"))
  assert_eq(timeline_kind_class("done"), timeline_kind_class("done"))
  assert_eq(proposal_card_class("pending"), proposal_card_class("pending"))
  assert_eq(files_tab_class(true), files_tab_class(true))
  assert_eq(delete_button_class(), delete_button_class())
  assert_eq(project_form_hint_class(), project_form_hint_class())
  // Markerless atoms have no leading space; marker-only helpers have no trailing space.
  assert_eq(luna_class("x", []), "x")
  assert_eq(luna_class("", []), "")
  assert_false(luna_class("", [hint_style]).has_prefix(" "))
  assert_false(luna_class("", [hint_style]).has_suffix(" "))
  // Resolving helpers never mutates or reorders the sheet.
  let _ = session_row_class(false)
  let _ = proposal_served_class(true)
  let _ = files_view_class()
  assert_eq(luna_css(), before)
}
