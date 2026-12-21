/// White-box tests for the session file-I/O helpers in `files.mbt`: the tolerant parsers for
/// `GET /api/host`, `/sources`, `/workspace`, `/artifacts` and the pin answer, plus the pure
/// formatting and body builders.
///
/// White-box because these are package-private, like `parsing_wbtest.mbt` and
/// `formatting_wbtest.mbt`. Everything here is a pure function of its arguments: no `@js`, no
/// DOM, no `fetch`, so the suite runs offline. The New form and the Files view wiring are
/// covered by `ui/test/wire.test.mjs` (jsdom), which this file does not duplicate.

///|
test "parse_host_files: true only for an explicit files:true" {
  assert_true(parse_host_files("{\"files\":true,\"host_bridge\":null}"))
  assert_false(parse_host_files("{\"files\":false,\"host_bridge\":null}"))
  assert_false(parse_host_files("{}"))
  assert_false(parse_host_files("{\"files\":\"true\"}"))
  assert_false(parse_host_files("not json"))
  assert_false(parse_host_files(""))
}

///|
test "path_basename, file_extension and is_image_path" {
  assert_eq(path_basename("sources/docs/note.txt"), "note.txt")
  assert_eq(path_basename("note.txt"), "note.txt")
  assert_eq(path_basename("a/b/"), "b")
  assert_eq(path_basename(""), "")
  assert_eq(path_basename("/"), "")
  assert_eq(file_extension("a/b/Chart.PNG"), "png")
  assert_eq(file_extension("archive.tar.gz"), "gz")
  assert_eq(file_extension("README"), "")
  assert_eq(file_extension(".gitignore"), "gitignore")
  // Raster images use the blob path; everything else is read as text and the server decides
  // whether it is previewable (SVG and HTML are source text, not images).
  assert_true(is_image_path("outputs/chart.png"))
  assert_true(is_image_path("photo.JPEG"))
  assert_true(is_image_path("a/b/anim.gif"))
  assert_true(is_image_path("pic.webp"))
  assert_false(is_image_path("outputs/report.md"))
  assert_false(is_image_path("diagram.svg"))
  assert_false(is_image_path("page.html"))
  assert_false(is_image_path("archive.bin"))
  assert_false(is_image_path("outputs"))
}

///|
test "size_text: bytes, KB, MB and GB with one decimal" {
  assert_eq(size_text(0.0), "0 B")
  assert_eq(size_text(512.0), "512 B")
  assert_eq(size_text(1023.0), "1023 B")
  assert_eq(size_text(1024.0), "1.0 KB")
  assert_eq(size_text(1536.0), "1.5 KB")
  assert_eq(size_text(1048576.0), "1.0 MB")
  assert_eq(size_text(2621440.0), "2.5 MB")
  assert_eq(size_text(1073741824.0), "1.0 GB")
  assert_eq(size_text(1610612736.0), "1.5 GB")
}

///|
test "epoch_text and created_at_text: Unix seconds become a UTC timestamp" {
  // The store records created_at as Unix seconds; the card shows a readable UTC value.
  assert_eq(epoch_text(0L), "1970-01-01 00:00 UTC")
  assert_eq(epoch_text(1797811320L), "2026-12-21 00:02 UTC")
  assert_eq(epoch_text(1797811380L), "2026-12-21 00:03 UTC")
  // A leap day and the last second of 1999 exercise the civil-date arithmetic.
  assert_eq(epoch_text(951782400L), "2000-02-29 00:00 UTC")
  assert_eq(epoch_text(946684799L), "1999-12-31 23:59 UTC")
  assert_eq(epoch_text(-1L), "1969-12-31 23:59 UTC")
  // A numeric field formats; a string field (a newer console sending ISO-8601) is shown as
  // sent; missing or mistyped values are blank.
  assert_eq(
    created_at_text(parse_json("{\"created_at\":1797811320}")),
    "2026-12-21 00:02 UTC",
  )
  assert_eq(
    created_at_text(parse_json("{\"created_at\":\"2026-12-21T00:02:00Z\"}")),
    "2026-12-21T00:02:00Z",
  )
  assert_eq(created_at_text(parse_json("{\"created_at\":true}")), "")
  assert_eq(created_at_text(parse_json("{}")), "")
}

///|
test "staged_state_text: the four chip states" {
  assert_eq(staged_state_text("ready"), "ready")
  assert_eq(staged_state_text("uploading"), "uploading…")
  assert_eq(staged_state_text("uploaded"), "uploaded")
  assert_eq(staged_state_text("failed"), "upload failed")
  // An unknown state (never produced by the UI) falls back to ready rather than blank.
  assert_eq(staged_state_text("weird"), "ready")
}

///|
test "workspace_root_text and artifact_from_text: indicators the views show" {
  let work_running = {
    root: "work",
    running: true,
    diff: false,
    entries: [],
    skipped: [],
    truncated: false,
  }
  let work_stopped = {
    root: "work",
    running: false,
    diff: true,
    entries: [],
    skipped: [],
    truncated: false,
  }
  let seed = {
    root: "seed",
    running: false,
    diff: false,
    entries: [],
    skipped: [],
    truncated: false,
  }
  assert_eq(
    workspace_root_text(work_running),
    "working copy — session is running",
  )
  assert_eq(
    workspace_root_text(work_stopped),
    "working copy — session is not running",
  )
  assert_eq(
    workspace_root_text(seed),
    "seed copy — the session has not started yet",
  )
  assert_eq(artifact_from_text("outputs"), "from outputs/")
  assert_eq(artifact_from_text("pinned"), "kept from workspace")
  assert_eq(artifact_from_text("other"), "other")
}

///|
test "parse_sources: bare array, {session,sources} envelope, and tolerant fields" {
  let bare = parse_sources(
    "[{\"id\":\"src_1\",\"kind\":\"upload\",\"title\":\"note.txt\"," +
    "\"path\":\"sources/note.txt\",\"bytes\":12,\"sha256\":\"abc\"," +
    "\"original_name\":\"note.txt\",\"created_at\":\"2026-12-21T00:00:00Z\"}]",
  )
  assert_eq(bare.length(), 1)
  assert_eq(bare[0].id, "src_1")
  assert_eq(bare[0].kind, "upload")
  assert_eq(bare[0].title, "note.txt")
  assert_eq(bare[0].path, "sources/note.txt")
  assert_eq(bare[0].bytes, 12.0)
  assert_eq(bare[0].original_name, "note.txt")
  // The handler may wrap the list with the session id; both spellings parse the same rows.
  let wrapped = parse_sources(
    "{\"session\":\"s1\",\"sources\":[{\"id\":\"src_2\",\"title\":\"b.txt\"," +
    "\"path\":\"sources/b.txt\",\"bytes\":3}]}",
  )
  assert_eq(wrapped.length(), 1)
  assert_eq(wrapped[0].id, "src_2")
  assert_eq(wrapped[0].title, "b.txt")
  // Missing and mistyped fields default instead of blanking the list; a missing array is empty.
  let odd = parse_sources(
    "{\"sources\":[{\"id\":7,\"bytes\":\"12\"},{\"title\":\"only-title\"}]}",
  )
  assert_eq(odd.length(), 2)
  assert_eq(odd[0].id, "7")
  assert_eq(odd[0].bytes, 0.0)
  assert_eq(odd[1].title, "only-title")
  assert_eq(parse_sources("{\"session\":\"s1\"}").length(), 0)
  assert_eq(parse_sources("{\"sources\":\"none\"}").length(), 0)
  assert_eq(parse_sources("[]").length(), 0)
  assert_eq(parse_sources("not json").length(), 0)
}

///|
test "parse_workspace: root, running, diff, entries, skipped, truncated" {
  let tree = parse_workspace(
    "{\"root\":\"work\",\"running\":true,\"diff\":true,\"entries\":[" +
    "{\"path\":\"outputs\",\"kind\":\"dir\",\"bytes\":0}," +
    "{\"path\":\"outputs/report.md\",\"kind\":\"file\",\"bytes\":1234}]," +
    "\"skipped\":[\".git\",\"node_modules\"],\"truncated\":true}",
  )
  match tree {
    Some(tree) => {
      assert_eq(tree.root, "work")
      assert_true(tree.running)
      assert_true(tree.diff)
      assert_true(tree.truncated)
      assert_eq(tree.entries.length(), 2)
      assert_eq(tree.entries[0].path, "outputs")
      assert_eq(tree.entries[0].kind, "dir")
      assert_eq(tree.entries[1].path, "outputs/report.md")
      assert_eq(tree.entries[1].bytes, 1234.0)
      assert_eq(tree.skipped.length(), 2)
      assert_eq(tree.skipped[0], ".git")
      assert_eq(tree.skipped[1], "node_modules")
    }
    None => fail("expected a workspace tree")
  }
  // A seed answer may omit most fields; the defaults are the safe ones (work root, not running,
  // no diff, empty list, not truncated). A non-string skipped entry is dropped, not rendered.
  match parse_workspace("{\"root\":\"seed\",\"skipped\":[4,\"target\"]}") {
    Some(tree) => {
      assert_eq(tree.root, "seed")
      assert_false(tree.running)
      assert_false(tree.diff)
      assert_eq(tree.entries.length(), 0)
      assert_eq(tree.skipped.length(), 1)
      assert_eq(tree.skipped[0], "target")
      assert_false(tree.truncated)
    }
    None => fail("expected a workspace tree")
  }
  // A missing root falls back to work (the listing the console always serves).
  match parse_workspace("{}") {
    Some(tree) => assert_eq(tree.root, "work")
    None => fail("expected a workspace tree")
  }
  // Anything that is not an object is not a tree (the view says the body was unexpected).
  assert_true(parse_workspace("[]") is None)
  assert_true(parse_workspace("not json") is None)
  assert_true(parse_workspace("null") is None)
}

///|
test "parse_artifacts: envelope, bare array and tolerant fields" {
  let list = parse_artifacts(
    "{\"session\":\"s1\",\"artifacts\":[" +
    "{\"id\":\"art_1\",\"title\":\"report.md\",\"path\":\"outputs/report.md\"," +
    "\"bytes\":42,\"sha256\":\"abc\",\"from\":\"outputs\"," +
    "\"created_at\":\"2026-12-21T00:00:00Z\"}," +
    "{\"id\":\"art_2\",\"title\":\"notes.txt\",\"path\":\"notes.txt\"," +
    "\"bytes\":7,\"from\":\"pinned\",\"created_at\":\"2026-12-21T00:01:00Z\"}]}",
  )
  assert_eq(list.length(), 2)
  assert_eq(list[0].id, "art_1")
  assert_eq(list[0].title, "report.md")
  assert_eq(list[0].path, "outputs/report.md")
  assert_eq(list[0].bytes, 42.0)
  assert_eq(list[0].from, "outputs")
  assert_eq(list[0].created_at, "2026-12-21T00:00:00Z")
  assert_eq(list[1].id, "art_2")
  assert_eq(list[1].from, "pinned")
  let bare = parse_artifacts("[{\"id\":\"art_3\",\"path\":\"outputs/a.txt\"}]")
  assert_eq(bare.length(), 1)
  assert_eq(bare[0].id, "art_3")
  assert_eq(bare[0].title, "")
  assert_eq(bare[0].bytes, 0.0)
  assert_eq(parse_artifacts("{\"session\":\"s1\"}").length(), 0)
  assert_eq(parse_artifacts("not json").length(), 0)
}

///|
test "parse_pin_artifact_id: reads {artifact:{id}} and tolerates other bodies" {
  assert_eq(
    parse_pin_artifact_id("{\"artifact\":{\"id\":\"art_9\"},\"created\":true}"),
    "art_9",
  )
  assert_eq(parse_pin_artifact_id("{\"artifact\":{\"title\":\"x\"}}"), "")
  assert_eq(parse_pin_artifact_id("{\"created\":false}"), "")
  assert_eq(parse_pin_artifact_id("not json"), "")
}

///|
test "new_upload_body and pin_body: exact JSON objects" {
  assert_eq(
    new_upload_body("docs/note.txt", 12.0),
    "{\"name\":\"docs/note.txt\",\"size\":12}",
  )
  // A non-integer size stays a JSON number, not a string.
  assert_eq(new_upload_body("a.bin", 1.5), "{\"name\":\"a.bin\",\"size\":1.5}")
  assert_eq(pin_body("outputs/report.md"), "{\"path\":\"outputs/report.md\"}")
}

///|
test "new_session_body: allow_shell and sources appear only when requested" {
  // A plain task body is unchanged from before file I/O existed.
  assert_eq(new_session_body("do the thing"), "{\"task\":\"do the thing\"}")
  // Run commands on, no files: allow_shell:true and no sources key.
  let shell = parse_json(new_session_body("run it", allow_shell=true))
  assert_eq(json_bool(shell, "allow_shell"), true)
  assert_true(json_field(shell, "sources") is Null)
  // Files attached: allow_shell:true plus the ordered upload ids as {kind:"upload", upload_id}.
  let with_files = parse_json(
    new_session_body("read these", model="limes-7b", allow_shell=true, sources=[
      "up_a", "up_b",
    ]),
  )
  assert_eq(json_string(with_files, "task"), "read these")
  assert_eq(json_string(with_files, "model"), "limes-7b")
  assert_eq(json_bool(with_files, "allow_shell"), true)
  match json_field(with_files, "sources") {
    Array(items) => {
      assert_eq(items.length(), 2)
      assert_eq(json_string(items[0], "kind"), "upload")
      assert_eq(json_string(items[0], "upload_id"), "up_a")
      assert_eq(json_string(items[1], "kind"), "upload")
      assert_eq(json_string(items[1], "upload_id"), "up_b")
    }
    _ => fail("expected a sources array")
  }
  // allow_shell:false is never emitted (the server treats absence as false); a non-empty
  // sources list with allow_shell absent would be refused by the server, so the form always
  // turns the grant on first.
  let no_shell = parse_json(new_session_body("plain", allow_shell=false))
  assert_true(json_field(no_shell, "allow_shell") is Null)
  assert_true(json_field(no_shell, "sources") is Null)
  // Upload ids are escaped like every other string value.
  let escaped = parse_json(
    new_session_body("t", allow_shell=true, sources=["up_\"x\""]),
  )
  match json_field(escaped, "sources") {
    Array(items) => assert_eq(json_string(items[0], "upload_id"), "up_\"x\"")
    _ => fail("expected a sources array")
  }
}

///|
test "explicit Run commands consent: files never grant shell on their own" {
  // Attaching files with the box unticked is exactly the blocked state; a tick or no files is
  // not. This truth table is the one the Create button and `create_new`/`submit_create` share.
  assert_true(files_need_shell_grant(true, false))
  assert_false(files_need_shell_grant(true, true))
  assert_false(files_need_shell_grant(false, false))
  assert_false(files_need_shell_grant(false, true))
  // The hint while blocked asks for the explicit tick and names the alternative (remove files).
  let blocked_hint = shell_hint_for(true, false)
  assert_true(blocked_hint.contains("Files are read through shell commands"))
  assert_true(blocked_hint.contains("tick Run commands to continue"))
  assert_true(blocked_hint.contains("remove the files"))
  // Once ticked, the hint says shell is on; it no longer asks for a tick.
  let on_hint = shell_hint_for(true, true)
  assert_true(on_hint.contains("Run commands is on"))
  assert_false(on_hint.contains("tick Run commands to continue"))
  // Without files the default is still off and explained.
  let off_hint = shell_hint_for(false, false)
  assert_true(off_hint.contains("Off by default"))
  // The submit refusal (Ctrl/⌘+Enter while blocked) carries both ways out.
  let refusal = shell_consent_error()
  assert_true(refusal.contains("tick Run commands to continue"))
  assert_true(refusal.contains("remove the files"))
  // A files-on create body is only ever built with allow_shell:true and the sources array; the
  // unticked case is refused by the form before `new_session_body` is called.
  let consented = parse_json(
    new_session_body("read", allow_shell=true, sources=["up_1"]),
  )
  assert_eq(json_bool(consented, "allow_shell"), true)
  match json_field(consented, "sources") {
    Array(items) => assert_eq(items.length(), 1)
    _ => fail("expected a sources array")
  }
}

///|
test "declared artifacts: label and the optional manifest hint copy" {
  // The model can declare deliverables in outputs/artifacts.json; those rows carry
  // from:"declared" and the declared title. The card label says who declared them.
  assert_eq(artifact_from_text("declared"), "declared by the agent")
  assert_eq(artifact_from_text("outputs"), "from outputs/")
  assert_eq(artifact_from_text("pinned"), "kept from workspace")
  assert_eq(artifact_from_text("other"), "other")
  // A declared row parses like any other artifact, keeping its title and workspace path.
  let list = parse_artifacts(
    "{\"session\":\"s1\",\"artifacts\":[{\"id\":\"art_d\",\"title\":\"Final report\"," +
    "\"path\":\"analysis/data.csv\",\"bytes\":12,\"from\":\"declared\"," +
    "\"created_at\":1797811320}]}",
  )
  assert_eq(list.length(), 1)
  assert_eq(list[0].title, "Final report")
  assert_eq(list[0].from, "declared")
  assert_eq(list[0].path, "analysis/data.csv")
  assert_eq(artifact_from_text(list[0].from), "declared by the agent")
}

///|
test "human-channel helpers: agent path, attach body and state words" {
  assert_eq(human_agent_path("note.txt"), "/human/files/note.txt")
  assert_eq(human_agent_path("docs/a b.txt"), "/human/files/docs/a b.txt")
  // The attach body names only the staged upload; the name comes from the upload's metadata.
  assert_eq(human_attach_body("up_1"), "{\"upload_id\":\"up_1\"}")
  let escaped = parse_json(human_attach_body("up_\"x\""))
  assert_eq(json_string(escaped, "upload_id"), "up_\"x\"")
  assert_eq(human_staged_text("ready"), "ready")
  assert_eq(human_staged_text("uploading"), "uploading…")
  assert_eq(human_staged_text("attaching"), "attaching…")
  assert_eq(human_staged_text("failed"), "failed")
  assert_eq(human_staged_text("weird"), "ready")
  // The confirmation names the agent path; several files say how many and where the last one is.
  assert_eq(
    human_attached_notice(1, "/human/files/a.txt"),
    "attached at /human/files/a.txt",
  )
  assert_eq(
    human_attached_notice(2, "/human/files/docs/b.txt"),
    "attached 2 files; last at /human/files/docs/b.txt",
  )
}

///|
test "parse_human_files: envelope, bare array and tolerant rows" {
  let list = parse_human_files(
    "{\"session\":\"s1\",\"files\":[{\"id\":\"hf_1\",\"name\":\"note.txt\"," +
    "\"path\":\"/human/files/note.txt\",\"bytes\":29,\"sha256\":\"abc\"," +
    "\"created_at\":1797811500},{\"id\":\"hf_2\",\"name\":\"docs/data.csv\",\"bytes\":8}]}",
  )
  assert_eq(list.length(), 2)
  assert_eq(list[0].id, "hf_1")
  assert_eq(list[0].name, "note.txt")
  assert_eq(list[0].path, "/human/files/note.txt")
  assert_eq(list[0].bytes, 29.0)
  // A row without a path gets the agent path built from its name; a bare array parses too.
  assert_eq(list[1].name, "docs/data.csv")
  assert_eq(list[1].path, "/human/files/docs/data.csv")
  assert_eq(list[1].bytes, 8.0)
  let bare = parse_human_files(
    "[{\"id\":\"hf_3\",\"name\":\"x.txt\",\"bytes\":1}]",
  )
  assert_eq(bare.length(), 1)
  assert_eq(bare[0].path, "/human/files/x.txt")
  // Missing/mistyped fields default; malformed or missing lists are empty, never an error.
  assert_eq(parse_human_files("{\"session\":\"s1\"}").length(), 0)
  assert_eq(parse_human_files("{\"files\":\"none\"}").length(), 0)
  assert_eq(parse_human_files("not json").length(), 0)
  assert_eq(parse_human_files("[]").length(), 0)
}

///|
test "parse_human_attach_path: reads {file:{path}} and tolerates other bodies" {
  assert_eq(
    parse_human_attach_path(
      "{\"file\":{\"id\":\"hf_1\",\"name\":\"note.txt\",\"path\":\"/human/files/note.txt\",\"bytes\":29}}",
    ),
    "/human/files/note.txt",
  )
  assert_eq(parse_human_attach_path("{\"file\":{\"name\":\"note.txt\"}}"), "")
  assert_eq(parse_human_attach_path("{\"ok\":true}"), "")
  assert_eq(parse_human_attach_path("not json"), "")
}

///|
test "human_attach_unavailable: explicit reasons for each disabled state" {
  let running = parse_detail(
    "{\"running\":true,\"backend\":\"local\",\"capabilities\":{\"send_message\":true," +
    "\"stop_command\":true,\"stop_session\":true}}",
  )
  let stopped = parse_detail(
    "{\"running\":false,\"backend\":\"local\",\"capabilities\":{\"send_message\":true," +
    "\"stop_command\":true,\"stop_session\":true}}",
  )
  let no_channel = parse_detail(
    "{\"running\":true,\"backend\":\"k8s\",\"capabilities\":{\"send_message\":false," +
    "\"stop_command\":false,\"stop_session\":true}}",
  )
  match (running, stopped, no_channel) {
    (Some(running), Some(stopped), Some(no_channel)) => {
      // Ready only when the session can take human input, is running and files are on.
      assert_eq(human_attach_unavailable(running, true), "")
      // Not running: the title says files are read while the agent runs.
      let stopped_reason = human_attach_unavailable(stopped, true)
      assert_true(
        stopped_reason.contains("Human files are read while the agent runs"),
      )
      assert_true(stopped_reason.contains("not running"))
      // No human channel (k8s): the same sentence Send uses explains the missing channel.
      let channel_reason = human_attach_unavailable(no_channel, true)
      assert_true(channel_reason.contains("No shared human channel"))
      // Files off on this console: the capability explanation, even if running/sendable.
      assert_eq(
        human_attach_unavailable(running, false),
        files_unavailable_text(),
      )
    }
    _ => fail("expected parsed session details")
  }
}

///|
test "source modes: files, repository and project are one mode, one shell grant" {
  // Exactly one selected mode; the controls clear each other, and the count lets the submit
  // guards refuse a mixed state defensively.
  assert_eq(source_mode(true, false, false), "files")
  assert_eq(source_mode(false, true, false), "repo")
  assert_eq(source_mode(false, false, true), "project")
  assert_eq(source_mode(false, false, false), "none")
  // Files win the label when a mixed state somehow exists, but the count is > 1.
  assert_eq(source_mode(true, true, true), "files")
  assert_eq(source_mode_count(false, false, false), 0)
  assert_eq(source_mode_count(true, false, false), 1)
  assert_eq(source_mode_count(false, true, false), 1)
  assert_eq(source_mode_count(false, false, true), 1)
  assert_eq(source_mode_count(true, true, false), 2)
  assert_eq(source_mode_count(true, false, true), 2)
  assert_eq(source_mode_count(false, true, true), 2)
  assert_eq(source_mode_count(true, true, true), 3)
  assert_true(source_selected(true, false, false))
  assert_true(source_selected(false, true, false))
  assert_true(source_selected(false, false, true))
  assert_false(source_selected(false, false, false))
  // Whitespace is not a repository URL; a real URL (https, http, file) is.
  assert_false(repo_source_selected(""))
  assert_false(repo_source_selected("   "))
  assert_true(repo_source_selected("https://example.com/o/r.git"))
  assert_true(repo_source_selected("  file:///tmp/r.git  "))
  // Every source mode needs the explicit tick; none of them auto-ticks.
  assert_true(source_needs_shell_grant(true, false))
  assert_false(source_needs_shell_grant(true, true))
  assert_false(source_needs_shell_grant(false, false))
  assert_true(mixed_sources_error().contains("Choose one source per session"))
}

///|
test "source shell hints and consent errors name the right source" {
  // Repo blocked: asks for the tick or clearing the repository (not "remove the files").
  let repo_blocked = source_shell_hint("repo", false)
  assert_true(
    repo_blocked.contains("A repository is read through shell commands"),
  )
  assert_true(repo_blocked.contains("tick Run commands to continue"))
  assert_true(repo_blocked.contains("clear the repository"))
  let repo_on = source_shell_hint("repo", true)
  assert_true(repo_on.contains("Run commands is on"))
  assert_true(repo_on.contains("repository"))
  assert_false(repo_on.contains("tick Run commands to continue"))
  // Project blocked: names the project and the cloned repository.
  let project_blocked = source_shell_hint("project", false)
  assert_true(project_blocked.contains("A project clones its repository"))
  assert_true(project_blocked.contains("tick Run commands to continue"))
  assert_true(project_blocked.contains("clear the project"))
  let project_on = source_shell_hint("project", true)
  assert_true(project_on.contains("Run commands is on"))
  assert_true(project_on.contains("project"))
  // Files keep the existing copy; no source keeps the off-by-default copy.
  assert_eq(source_shell_hint("files", false), shell_hint_for(true, false))
  assert_eq(source_shell_hint("files", true), shell_hint_for(true, true))
  assert_eq(source_shell_hint("none", false), shell_hint_for(false, false))
  // The form error shown for a blocked Ctrl+Enter names the source's way out.
  assert_true(
    source_shell_consent_error("repo").contains("clear the repository"),
  )
  assert_true(
    source_shell_consent_error("project").contains("clear the project"),
  )
  assert_eq(source_shell_consent_error("files"), shell_consent_error())
}

///|
test "new_session_body: repository and project sources, one mode per body" {
  // Repository without a ref: a git source with url only (no ref key).
  let plain_repo = parse_json(
    new_session_body(
      "fix the bug",
      allow_shell=true,
      repo_url="https://example.com/o/r.git",
    ),
  )
  assert_eq(json_string(plain_repo, "task"), "fix the bug")
  assert_eq(json_bool(plain_repo, "allow_shell"), true)
  assert_true(json_field(plain_repo, "project_id") is Null)
  match json_field(plain_repo, "sources") {
    Array(items) => {
      assert_eq(items.length(), 1)
      assert_eq(json_string(items[0], "kind"), "git")
      assert_eq(json_string(items[0], "url"), "https://example.com/o/r.git")
      assert_true(json_field(items[0], "ref") is Null)
      assert_true(json_field(items[0], "upload_id") is Null)
    }
    _ => fail("expected a git sources array")
  }
  // Repository with a ref: `ref` is present.
  let ref_repo = parse_json(
    new_session_body(
      "fix",
      allow_shell=true,
      repo_url="https://example.com/o/r.git",
      repo_ref="v1.2.3",
    ),
  )
  match json_field(ref_repo, "sources") {
    Array(items) => {
      assert_eq(json_string(items[0], "kind"), "git")
      assert_eq(json_string(items[0], "ref"), "v1.2.3")
    }
    _ => fail("expected a git sources array")
  }
  // A project session sends `project_id` and no `sources` (the server clones the project's
  // repository itself). A passed upload list is ignored because the caller sends one mode.
  let project = parse_json(
    new_session_body(
      "do it",
      allow_shell=true,
      sources=["up_1"],
      project_id="prj_abc",
    ),
  )
  assert_eq(json_string(project, "project_id"), "prj_abc")
  assert_true(json_field(project, "sources") is Null)
  // Uploads keep their exact shape (files mode unchanged).
  let uploads = parse_json(
    new_session_body("read", allow_shell=true, sources=["up_1", "up_2"]),
  )
  match json_field(uploads, "sources") {
    Array(items) => {
      assert_eq(items.length(), 2)
      assert_eq(json_string(items[0], "kind"), "upload")
      assert_eq(json_string(items[0], "upload_id"), "up_1")
      assert_true(json_field(items[0], "url") is Null)
    }
    _ => fail("expected an upload sources array")
  }
  // A plain task body stays exactly {"task":...}, and a repo/project body never carries
  // allow_shell:false.
  assert_eq(new_session_body("plain"), "{\"task\":\"plain\"}")
  assert_true(
    json_field(
      parse_json(new_session_body("x", repo_url="https://e/x")),
      "allow_shell",
    )
    is Null,
  )
  // URL/ref strings are escaped like every other JSON string.
  let escaped = parse_json(
    new_session_body(
      "t",
      allow_shell=true,
      repo_url="https://e/x?a=\"b\"",
      repo_ref="a\"b",
    ),
  )
  match json_field(escaped, "sources") {
    Array(items) => {
      assert_eq(json_string(items[0], "url"), "https://e/x?a=\"b\"")
      assert_eq(json_string(items[0], "ref"), "a\"b")
    }
    _ => fail("expected a git sources array")
  }
}

///|
test "git sources: parse fields and detect a repository source" {
  let list = parse_sources(
    "{\"session\":\"s1\",\"sources\":[{\"id\":\"src_git\",\"kind\":\"git\"," +
    "\"title\":\"owner/repo\",\"path\":\"\",\"bytes\":0,\"sha256\":\"\"," +
    "\"original_name\":\"https://example.com/o/r.git\"," +
    "\"url\":\"https://example.com/o/r.git\",\"ref\":\"main\"," +
    "\"commit\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"created_at\":1797811200}]}",
  )
  assert_eq(list.length(), 1)
  assert_eq(list[0].kind, "git")
  assert_eq(list[0].title, "owner/repo")
  assert_eq(list[0].path, "")
  assert_eq(list[0].bytes, 0.0)
  assert_eq(list[0].url, "https://example.com/o/r.git")
  assert_eq(list[0].git_ref, "main")
  assert_eq(list[0].commit, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
  assert_true(has_git_source_in(list))
  // A git row without a ref parses with ""; uploads have empty git fields and are not a repo.
  let no_ref = parse_sources(
    "[{\"id\":\"src_g\",\"kind\":\"git\",\"title\":\"r\",\"url\":\"file:///r.git\"}]",
  )
  assert_eq(no_ref[0].git_ref, "")
  assert_eq(no_ref[0].commit, "")
  let uploads = parse_sources(
    "[{\"id\":\"src_u\",\"kind\":\"upload\",\"title\":\"a.txt\",\"path\":\"sources/a.txt\",\"bytes\":3}]",
  )
  assert_eq(uploads[0].url, "")
  assert_eq(uploads[0].git_ref, "")
  assert_eq(uploads[0].commit, "")
  assert_false(has_git_source_in(uploads))
  assert_false(has_git_source_in([]))
  assert_true(has_git_source_in(no_ref))
}

///|
test "projects: body, parse, excerpt, label and timestamps" {
  // ref is omitted when blank; instructions are always sent (may be empty).
  assert_eq(
    project_body("demo", "https://example.com/o/r.git", "", "read README"),
    "{\"name\":\"demo\",\"repo_url\":\"https://example.com/o/r.git\",\"instructions\":\"read README\"}",
  )
  let with_ref = parse_json(
    project_body("demo", "https://example.com/o/r.git", "main", ""),
  )
  assert_eq(json_string(with_ref, "name"), "demo")
  assert_eq(json_string(with_ref, "repo_url"), "https://example.com/o/r.git")
  assert_eq(json_string(with_ref, "ref"), "main")
  assert_eq(json_string(with_ref, "instructions"), "")
  assert_eq(
    project_body("a\"b", "https://e/x", "", "line1\nline2"),
    "{\"name\":\"a\\\"b\",\"repo_url\":\"https://e/x\",\"instructions\":\"line1\\nline2\"}",
  )

  let projects = parse_projects(
    "{\"projects\":[{\"id\":\"prj_1\",\"name\":\"Alpha\",\"repo_url\":\"https://e/a.git\"," +
    "\"ref\":\"main\",\"instructions\":\"Do the thing\",\"created_at\":1797811320," +
    "\"updated_at\":1797811380},{\"id\":\"prj_2\",\"name\":\"Beta\"," +
    "\"repo_url\":\"file:///b.git\",\"ref\":null,\"instructions\":\"\",\"created_at\":0," +
    "\"updated_at\":0}]}",
  )
  assert_eq(projects.length(), 2)
  assert_eq(projects[0].id, "prj_1")
  assert_eq(projects[0].name, "Alpha")
  assert_eq(projects[0].repo_url, "https://e/a.git")
  assert_eq(projects[0].git_ref, "main")
  assert_eq(projects[0].instructions, "Do the thing")
  assert_eq(projects[0].created_at, "2026-12-21 00:02 UTC")
  assert_eq(projects[0].updated_at, "2026-12-21 00:03 UTC")
  assert_eq(projects[1].git_ref, "")
  assert_eq(projects[1].created_at, "1970-01-01 00:00 UTC")
  // Bare array and tolerant rows: missing/mistyped fields default; malformed bodies are empty.
  let bare = parse_projects("[{\"id\":\"prj_3\",\"name\":\"Gamma\"}]")
  assert_eq(bare.length(), 1)
  assert_eq(bare[0].repo_url, "")
  assert_eq(bare[0].updated_at, "")
  assert_eq(parse_projects("{\"projects\":\"none\"}").length(), 0)
  assert_eq(parse_projects("not json").length(), 0)

  // Label matching and fallback: a deleted/unknown project still identifies the session by id.
  assert_eq(project_label(projects, "prj_1"), "Alpha")
  assert_eq(project_label(projects, "prj_missing"), "prj_missing")
  assert_eq(project_label([], "prj_1"), "prj_1")

  // Excerpt: short text unchanged, long text cut at 120 chars plus an ellipsis, blank stays blank.
  assert_eq(project_excerpt("  short  "), "short")
  assert_eq(project_excerpt(""), "")
  let long = "x".repeat(200)
  let cut = project_excerpt(long)
  assert_eq(cut.length(), 121)
  assert_true(cut.has_suffix("…"))
}

///|
test "push helpers: body, default branch and disabled reasons" {
  // Blank branch sends {} so the server defaults to limes/<session>; a typed branch is sent.
  assert_eq(push_body(""), "{}")
  assert_eq(push_body("feature/x"), "{\"branch\":\"feature/x\"}")
  assert_eq(json_string(parse_json(push_body("a\"b")), "branch"), "a\"b")
  // Push is only for a finished repo session with loaded sources.
  assert_eq(push_unavailable_reason(false, true, true), "")
  assert_true(
    push_unavailable_reason(true, true, true).contains("still running"),
  )
  assert_true(push_unavailable_reason(false, false, true).contains("Loading"))
  assert_true(
    push_unavailable_reason(false, true, false).contains(
      "no git repository source",
    ),
  )
  // A running non-repo session reports running first (a person must stop it either way).
  assert_true(
    push_unavailable_reason(true, true, false).contains("still running"),
  )
}

///|
test "time_field_text: a chosen timestamp field, numeric or string" {
  let row = parse_json(
    "{\"created_at\":1797811320,\"updated_at\":\"2026-12-21T00:02:00Z\"}",
  )
  assert_eq(time_field_text(row, "created_at"), "2026-12-21 00:02 UTC")
  assert_eq(time_field_text(row, "updated_at"), "2026-12-21T00:02:00Z")
  assert_eq(time_field_text(row, "missing"), "")
  assert_eq(time_field_text(parse_json("[]"), "created_at"), "")
}
