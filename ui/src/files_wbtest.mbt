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
