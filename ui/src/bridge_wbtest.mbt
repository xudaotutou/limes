///|
/// White-box tests for the P2 local host bridge helpers in `bridge.mbt`: `/api/host` host
/// capability parsing, URL/header helpers, the changed-path parser, candidate building, plan
/// and warning text, snapshot summary/skip display, save labels/results and bridge error
/// mapping, plus the Freehand copy.
///
/// White-box because the helpers are package-private. Everything here is a pure function of
/// its arguments: no `@js`, no DOM, no `fetch`, so the suite runs offline. The DOM wiring and
/// the fake-bridge HTTP flows are covered by `ui/test/wire.test.mjs`.

///|
/// A fake bridge capability for URL/header tests.
fn wb_bridge(url : String, token : String) -> BridgeInfo {
  { url, token, }
}

///|
/// An artifact row for candidate-building tests.
fn wb_artifact(id : String, path : String, from : String) -> ArtifactInfo {
  {
    id,
    title: path_basename(path),
    path,
    bytes: 42.0,
    from,
    created_at: "2026-12-21 00:00 UTC",
  }
}

///|
test "host capabilities: files plus null, missing, valid and invalid host_bridge" {
  // K8s/remote or an older console: null/missing is the normal no-bridge state (not an error).
  for
    body in [
      "{\"files\":true,\"host_bridge\":null}", "{\"files\":true}", "{\"files\":false,\"host_bridge\":null}",
    ] {
    let caps = parse_host_capabilities(body)
    assert_true(
      caps.files == (body != "{\"files\":false,\"host_bridge\":null}"),
    )
    assert_true(caps.bridge is None)
    assert_eq(caps.bridge_error, "")
    assert_true(parse_host_bridge(body) is None)
  }
  // A valid loopback bridge is kept (URL + token), never the other way round.
  let body = "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:4321\",\"token\":\"0123456789abcdef\"}}"
  let caps = parse_host_capabilities(body)
  assert_true(caps.files)
  assert_eq(caps.bridge_error, "")
  match caps.bridge {
    Some(bridge) => {
      assert_eq(bridge.url, "http://127.0.0.1:4321")
      assert_eq(bridge.token, "0123456789abcdef")
    }
    None => assert_true(false)
  }
  assert_eq(
    parse_host_bridge(
      "{\"host_bridge\":{\"url\":\"http://localhost:8080\",\"token\":\"tok\"}}",
    ).unwrap().url,
    "http://localhost:8080",
  )
  assert_eq(
    parse_host_bridge(
      "{\"host_bridge\":{\"url\":\"http://[::1]:9000/\",\"token\":\"tok\"}}",
    ).unwrap().url,
    "http://[::1]:9000/",
  )
  // A malformed object is treated as no bridge AND leaves an invalid-bridge fact; the token
  // or URL is never echoed.
  for
    bad in [
      "{\"files\":true,\"host_bridge\":{\"url\":\"https://127.0.0.1:4321\",\"token\":\"tok\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://example.com:4321\",\"token\":\"tok\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:4321/path\",\"token\":\"tok\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://user@127.0.0.1:1\",\"token\":\"tok\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:4321\",\"token\":\"\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:4321\",\"token\":\"bad token\"}}",
      "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:4321\"}}", "{\"files\":true,\"host_bridge\":{\"url\":\"http://127.0.0.1:abc\",\"token\":\"tok\"}}",
      "{\"files\":true,\"host_bridge\":\"http://127.0.0.1:4321\"}", "{\"files\":true,\"host_bridge\":[]}",
    ] {
    let caps = parse_host_capabilities(bad)
    assert_true(caps.files)
    assert_true(caps.bridge is None)
    assert_eq(caps.bridge_error, bridge_invalid_text())
    assert_false(caps.bridge_error.contains("tok"))
  }
  // Not JSON / empty stays like an older console: files off, no bridge, no extra fact.
  for bad in ["not json", "", "[]"] {
    let caps = parse_host_capabilities(bad)
    assert_false(caps.files)
    assert_true(caps.bridge is None)
    assert_eq(caps.bridge_error, "")
  }
}

///|
test "bridge URL and header helpers: bearer only in the header, never in the URL" {
  let bridge = wb_bridge("http://127.0.0.1:4321/", "s3cr3t-token")
  assert_eq(bridge_url(bridge, "/grants"), "http://127.0.0.1:4321/grants")
  assert_eq(bridge_url(bridge, "grants"), "http://127.0.0.1:4321/grants")
  assert_eq(
    bridge_url(bridge, "/grants/g1/files?path=a%2Fb&confirm=0"),
    "http://127.0.0.1:4321/grants/g1/files?path=a%2Fb&confirm=0",
  )
  assert_eq(bridge_auth_header(bridge), "Bearer s3cr3t-token")
  assert_false(bridge_url(bridge, "/grants").contains("s3cr3t-token"))
  assert_false(bridge_auth_header(bridge).contains("devtoken"))
  // URL validation accepts the three loopback hosts and rejects everything else.
  assert_true(is_loopback_bridge_url("http://127.0.0.1:4321"))
  assert_true(is_loopback_bridge_url("http://localhost:8080"))
  assert_true(is_loopback_bridge_url("http://[::1]:9000/"))
  assert_true(is_loopback_bridge_url("http://127.0.0.1"))
  assert_false(is_loopback_bridge_url("http://127.0.0.2:4321"))
  assert_false(is_loopback_bridge_url("https://127.0.0.1:4321"))
  assert_false(is_loopback_bridge_url("http://127.0.0.1:4321/api"))
  assert_false(is_loopback_bridge_url("http://127.0.0.1:4321?x=1"))
  assert_false(is_loopback_bridge_url("http://127.0.0.1:4321#frag"))
  assert_false(is_loopback_bridge_url("http://[::1]x:1"))
  assert_false(is_loopback_bridge_url("http://localhost:"))
  assert_false(is_loopback_bridge_url(""))
}

///|
test "snapshot summary, skipped display and Freehand copy" {
  assert_eq(
    snapshot_summary_text(3, 1572864.0, 2),
    "3 files, 1.5 MB; skipped 2 entries",
  )
  assert_eq(snapshot_summary_text(1, 42.0, 1), "1 file, 42 B; skipped 1 entry")
  assert_eq(snapshot_summary_text(0, 0.0, 0), "0 files, 0 B; skipped 0 entries")
  assert_eq(snapshot_confirm_label(3), "Snapshot 3 files")
  assert_eq(snapshot_confirm_label(1), "Snapshot 1 file")
  assert_eq(snapshot_confirm_label(0), "Snapshot 0 files")
  assert_eq(
    snapshot_progress_text(3, 12, "docs/plan.txt"),
    "Uploading 3/12: docs/plan.txt",
  )
  let skips = [
    {
      path: ".env",
      kind: "file",
      reason: "secret pattern (never snapshotted)",
    },
    { path: "node_modules", kind: "dir", reason: "skipped build directory", },
  ]
  assert_eq(
    skipped_entry_lines(skips).join(" | "),
    ".env — secret pattern (never snapshotted) | node_modules — skipped build directory",
  )
  // The summary panel's Freehand statement is a person-action fact: nothing runs by itself.
  assert_true(snapshot_freehand_text().contains("nothing is run automatically"))
  assert_true(
    snapshot_freehand_text().contains("person") ||
    snapshot_freehand_text().contains("sources"),
  )
  assert_true(save_freehand_text().contains("nothing is saved automatically"))
  assert_true(bridge_unavailable_text().contains("not available"))
  assert_true(bridge_invalid_text().contains("invalid local host bridge"))
}

///|
test "parse_folder_grant: summary counts, skipped entries and truncation" {
  let body = "{\"grant_id\":\"g_snap\",\"name\":\"notes\",\"purpose\":\"snapshot\",\"summary\":{\"files\":2,\"bytes\":2048,\"skipped\":[{\"path\":\".env\",\"kind\":\"file\",\"reason\":\"secret pattern (never snapshotted)\"}],\"truncated\":true}}"
  match parse_folder_grant(body) {
    Some(grant) => {
      assert_eq(grant.id, "g_snap")
      assert_eq(grant.name, "notes")
      assert_eq(grant.files, 2)
      assert_eq(grant.bytes, 2048.0)
      assert_true(grant.truncated)
      assert_eq(grant.skipped.length(), 1)
      assert_eq(grant.skipped[0].path, ".env")
      assert_eq(grant.skipped[0].kind, "file")
      assert_eq(grant.skipped[0].reason, "secret pattern (never snapshotted)")
    }
    None => assert_true(false)
  }
  // An empty folder is a valid grant; the panel disables confirm and says it is empty.
  match
    parse_folder_grant(
      "{\"grant_id\":\"g0\",\"name\":\"empty\",\"purpose\":\"snapshot\",\"summary\":{\"files\":0,\"bytes\":0,\"skipped\":[]}}",
    ) {
    Some(grant) => {
      assert_eq(grant.files, 0)
      assert_eq(
        snapshot_summary_text(grant.files, grant.bytes, grant.skipped.length()),
        "0 files, 0 B; skipped 0 entries",
      )
      assert_eq(snapshot_confirm_label(grant.files), "Snapshot 0 files")
    }
    None => assert_true(false)
  }
  // No grant id means the answer is not a grant.
  assert_true(parse_folder_grant("{\"name\":\"x\"}") is None)
  assert_true(parse_folder_grant("{\"grant_id\":\"\"}") is None)
  assert_true(parse_folder_grant("not json") is None)
}

///|
test "parse_bridge_grant and cancelled answers" {
  match
    parse_bridge_grant(
      "{\"grant_id\":\"g_save\",\"name\":\"exports\",\"purpose\":\"save\",\"summary\":{}}",
    ) {
    Some(grant) => {
      assert_eq(grant.id, "g_save")
      assert_eq(grant.name, "exports")
    }
    None => assert_true(false)
  }
  // A root folder falls back to the bridge's documented display name.
  match parse_bridge_grant("{\"grant_id\":\"g_root\",\"name\":\"\"}") {
    Some(grant) => assert_eq(grant.name, "folder")
    None => assert_true(false)
  }
  assert_true(parse_bridge_grant("{\"name\":\"x\"}") is None)
  assert_true(parse_bridge_grant("") is None)
  assert_true(bridge_cancelled("{\"cancelled\":true}"))
  assert_false(bridge_cancelled("{\"cancelled\":false}"))
  assert_false(bridge_cancelled("{}"))
  assert_false(bridge_cancelled("not json"))
}

///|
test "parse_folder_manifest: rows, empty manifest and malformed answers" {
  let body = "{\"grant_id\":\"g1\",\"name\":\"docs\",\"purpose\":\"snapshot\",\"files\":[{\"path\":\"a.md\",\"size\":12,\"sha256\":\"aa\"},{\"path\":\"sub/b.txt\",\"size\":3,\"sha256\":\"bb\"}]}"
  match parse_folder_manifest(body) {
    Some(files) => {
      assert_eq(files.length(), 2)
      assert_eq(files[0].path, "a.md")
      assert_eq(files[0].size, 12.0)
      assert_eq(files[0].sha256, "aa")
      assert_eq(files[1].path, "sub/b.txt")
    }
    None => assert_true(false)
  }
  match parse_folder_manifest("{\"files\":[]}") {
    Some(files) => assert_eq(files.length(), 0)
    None => assert_true(false)
  }
  // A body without a files array (or an error body) is not an empty successful manifest.
  assert_true(parse_folder_manifest("{\"error\":\"no such grant\"}") is None)
  assert_true(parse_folder_manifest("{\"files\":{}}") is None)
  assert_true(parse_folder_manifest("not json") is None)
  assert_true(parse_folder_manifest("") is None)
}

///|
test "parse_changed_paths: diff --git lines, spaces, duplicates and malformed lines" {
  let diff = "diff --git a/notes.md b/notes.md\nindex 111..222 100644\n--- a/notes.md\n+++ b/notes.md\n@@ -1 +1 @@\n-hello\n+hello world\ndiff --git a/src/app.py b/src/app.py\n--- a/src/app.py\n+++ b/src/app.py\n@@ -1 +1 @@\n-x\ndiff --git a/docs/my file.txt b/docs/my file.txt\n--- a/docs/my file.txt\n+++ b/docs/my file.txt\n@@ -1 +1 @@\n-a\ndiff --git a/notes.md b/notes.md\n--- a/notes.md\n+++ b/notes.md\n"
  let paths = parse_changed_paths(diff)
  assert_eq(paths.join(","), "notes.md,src/app.py,docs/my file.txt,notes.md")
  // CRLF endings are tolerated.
  assert_eq(
    parse_changed_paths(
      "diff --git a/win.txt b/win.txt\r\ndiff --git a/two words.md b/two words.md\r\n",
    ).join(","),
    "win.txt,two words.md",
  )
  // Asymmetric or empty paths are rejected rather than guessed.
  // Rename/copy lines are asymmetric: the destination (`b/`) path is the changed file.
  assert_eq(
    parse_changed_paths("diff --git a/old.txt b/new.txt\n").join(","),
    "new.txt",
  )
  assert_eq(
    parse_changed_paths("diff --git a/old name.txt b/new name.txt\n").join(","),
    "new name.txt",
  )
  assert_eq(parse_changed_paths("diff --git a/one b/\n").length(), 0)
  assert_eq(parse_changed_paths("diff --git a/ b/\n").length(), 0)
  assert_eq(parse_changed_paths("").length(), 0)
  // Headerless unified diffs (older sessions, or a diff without git headers): modified,
  // added (`--- /dev/null`), removed (`+++ /dev/null`), spaces, CRLF and repeated headers.
  assert_eq(parse_changed_paths("--- a/x\n+++ b/x\n").join(","), "x")
  assert_eq(
    parse_changed_paths(
      "--- /dev/null\n+++ b/new.md\n@@ -0,0 +1 @@\n+hi\n--- a/old name.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-bye\n",
    ).join(","),
    "new.md,old name.txt",
  )
  assert_eq(
    parse_changed_paths(
      "--- a/multi.txt\n+++ b/multi.txt\n@@ -1 +1 @@\n-a\n+b\n--- a/multi.txt\n+++ b/multi.txt\n@@ -9 +9 @@\n-c\n+d\n",
    ).join(","),
    "multi.txt",
  )
  assert_eq(
    parse_changed_paths(
      "--- a/win.txt\r\n+++ b/win.txt\r\n--- a/gone.txt\r\n+++ /dev/null\r\n",
    ).join(","),
    "win.txt,gone.txt",
  )
  // Malformed headerless lines never contribute.
  assert_eq(parse_changed_paths("--- a/\n+++ b/\n").length(), 0)
  assert_eq(parse_changed_paths("+++ b/orphan.txt\n").length(), 0)
  // The host's actual deletion shape, with the git header.
  assert_eq(
    parse_changed_paths(
      "diff --git a/notes.md b/notes.md\n--- a/notes.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-hi\n",
    ).join(","),
    "notes.md",
  )
}

///|
test "build_save_candidates: artifacts first checked, changed unchecked, dedupe by path, keep prior checks" {
  let artifacts = [
    wb_artifact("art_report", "outputs/report.md", "outputs"),
    wb_artifact("art_chart", "outputs/chart.png", "outputs"),
    wb_artifact("art_dup", "outputs/report.md", "pinned"),
  ]
  let changed = ["notes.md", "outputs/report.md", "src/app.py", "notes.md"]
  let candidates = build_save_candidates(artifacts, changed, [])
  // 2 artifacts (duplicate path dropped) then 2 changed files (the artifact path wins, notes deduped).
  assert_eq(
    candidates.map(fn(c) { c.kind + ":" + c.path }).join(" | "),
    "artifact:outputs/report.md | artifact:outputs/chart.png | changed:notes.md | changed:src/app.py",
  )
  assert_eq(
    candidates.map(fn(c) { if c.checked { "1" } else { "0" } }).join(""),
    "1100",
  )
  assert_eq(candidates[0].artifact_id, "art_report")
  assert_eq(candidates[2].artifact_id, "")
  assert_eq(
    selected_save_paths(candidates).join(","),
    "outputs/report.md,outputs/chart.png",
  )
  assert_eq(selected_save_candidates(candidates).length(), 2)
  // A refresh keeps the person's checks by path: chart unticked, notes ticked.
  let previous = [
    {
      path: "outputs/chart.png",
      kind: "artifact",
      artifact_id: "art_chart",
      bytes: 42.0,
      checked: false,
    },
    {
      path: "notes.md",
      kind: "changed",
      artifact_id: "",
      bytes: 0.0,
      checked: true,
    },
  ]
  let refreshed = build_save_candidates(artifacts, changed, previous)
  assert_eq(
    refreshed.map(fn(c) { if c.checked { "1" } else { "0" } }).join(""),
    "1010",
  )
  // A brand-new candidate defaults to artifact=checked, changed=unchecked.
  let more = build_save_candidates(
    [wb_artifact("a", "outputs/new.md", "outputs")],
    ["new.txt", "outputs/new.md"],
    previous,
  )
  assert_eq(
    more
    .map(fn(c) { (if c.checked { "1" } else { "0" }) + ":" + c.path })
    .join(" | "),
    "1:outputs/new.md | 0:new.txt",
  )
  // Empty artifact paths are skipped; no candidates is an empty list.
  assert_eq(
    build_save_candidates([wb_artifact("e", "", "outputs")], [], []).length(),
    0,
  )
}

///|
test "save plan parsing and warning text" {
  let plan_body = "{\"files\":[{\"path\":\"outputs/report.md\",\"exists\":true,\"changed_since_snapshot\":false},{\"path\":\"notes.md\",\"exists\":true,\"changed_since_snapshot\":true}],\"overwrites\":[\"outputs/report.md\"],\"changed_since_snapshot\":[\"notes.md\"],\"requires_confirmation\":true}"
  match parse_save_plan(plan_body) {
    Some(plan) => {
      assert_true(plan.requires_confirmation)
      // The existing `notes.md` is both an overwrite target and changed since the snapshot.
      assert_eq(plan.overwrites.join(","), "outputs/report.md,notes.md")
      assert_eq(plan.changed.join(","), "notes.md")
      assert_eq(
        save_warning_text(plan),
        "Overwrite: outputs/report.md, notes.md (already in the destination; confirming will overwrite these files); Changed since snapshot: notes.md (the destination file changed since it was snapshotted)",
      )
    }
    None => assert_true(false)
  }
  // No conflicts: no warning and no confirmation.
  match
    parse_save_plan(
      "{\"files\":[{\"path\":\"new.md\",\"exists\":false,\"changed_since_snapshot\":false}],\"overwrites\":[],\"changed_since_snapshot\":[],\"requires_confirmation\":false}",
    ) {
    Some(plan) => {
      assert_false(plan.requires_confirmation)
      assert_eq(save_warning_text(plan), "")
    }
    None => assert_true(false)
  }
  // A 409 body uses `conflicts` instead of `overwrites`; both share the warning path.
  match
    parse_save_plan(
      "{\"error\":\"file exists: outputs/report.md; set confirm=1 to overwrite\",\"conflicts\":[\"outputs/report.md\"],\"changed_since_snapshot\":[]}",
    ) {
    Some(plan) => {
      assert_true(plan.requires_confirmation)
      assert_eq(plan.overwrites.join(","), "outputs/report.md")
      assert_eq(
        save_warning_text(plan),
        "Overwrite: outputs/report.md (already in the destination; confirming will overwrite these files)",
      )
    }
    None => assert_true(false)
  }
  // `requires_confirmation: false` with a listed conflict still warns (never auto-overwrite).
  match
    parse_save_plan(
      "{\"overwrites\":[\"a\"],\"changed_since_snapshot\":[],\"requires_confirmation\":false}",
    ) {
    Some(plan) => assert_true(plan.requires_confirmation)
    None => assert_true(false)
  }
  // Two changed paths join with a comma.
  match
    parse_save_plan(
      "{\"overwrites\":[],\"changed_since_snapshot\":[\"a\",\"b\"],\"requires_confirmation\":true}",
    ) {
    Some(plan) =>
      assert_eq(
        save_warning_text(plan),
        "Changed since snapshot: a, b (the destination file changed since it was snapshotted)",
      )
    None => assert_true(false)
  }
  // A plan that carries only `files` still derives its overwrite/changed facts.
  match
    parse_save_plan(
      "{\"files\":[{\"path\":\"a\",\"exists\":true,\"changed_since_snapshot\":false},{\"path\":\"b\",\"exists\":true,\"changed_since_snapshot\":true}],\"requires_confirmation\":false}",
    ) {
    Some(plan) => {
      assert_true(plan.requires_confirmation)
      assert_eq(plan.overwrites.join(","), "a,b")
      assert_eq(plan.changed.join(","), "b")
    }
    None => assert_true(false)
  }
  assert_true(parse_save_plan("not json") is None)
  assert_true(parse_save_plan("[]") is None)
}

///|
test "save labels, result facts and plan body" {
  assert_eq(save_confirm_label(3), "Save 3 files")
  assert_eq(save_confirm_label(1), "Save 1 file")
  assert_eq(save_confirm_label(0), "Save 0 files")
  assert_eq(save_destination_text(""), "No folder chosen yet.")
  assert_eq(save_destination_text("exports"), "Destination: exports")
  assert_eq(
    save_result_text(["outputs/report.md", "notes.md"], []),
    "Written: outputs/report.md, notes.md",
  )
  assert_eq(
    save_result_text(["outputs/report.md"], ["old.txt"]),
    "Written: outputs/report.md. Skipped (no longer in the workspace): old.txt",
  )
  assert_eq(
    save_result_text([], ["old.txt"]),
    "Skipped (no longer in the workspace): old.txt",
  )
  assert_eq(save_result_text([], []), "")
  assert_eq(
    save_failure_text([
      { path: "a.md", message: "HTTP 500: boom", },
      { path: "b.md", message: "HTTP 413: too large", },
    ]),
    "Failed: a.md — HTTP 500: boom; b.md — HTTP 413: too large",
  )
  assert_eq(
    save_plan_body(["outputs/report.md", "notes.md"]),
    "{\"paths\":[\"outputs/report.md\",\"notes.md\"]}",
  )
  assert_eq(save_plan_body([]), "{\"paths\":[]}")
}

///|
test "bridge error mapping: status + the bridge's own sentence, picker prefix, no token" {
  assert_eq(
    bridge_error_message(401, "{\"error\":\"missing or invalid bearer token\"}"),
    "the host bridge rejected the bridge token (HTTP 401): missing or invalid bearer token; restart the console to refresh the bridge token",
  )
  assert_eq(
    bridge_error_message(403, "{\"error\":\"origin not allowed\"}"),
    "the host bridge refused the request (HTTP 403): origin not allowed",
  )
  assert_eq(
    bridge_error_message(
      409, "{\"error\":\"file exists: a.md; set confirm=1 to overwrite\"}",
    ),
    "the host bridge returned HTTP 409: file exists: a.md; set confirm=1 to overwrite",
  )
  assert_eq(
    bridge_error_message(413, "{\"error\":\"file is too large\"}"),
    "the host bridge returned HTTP 413: file is too large",
  )
  // A non-JSON error body falls back to the raw body, and an empty one says so.
  assert_eq(
    bridge_error_message(500, "boom"),
    "the host bridge returned HTTP 500: boom",
  )
  assert_eq(
    bridge_error_message(500, ""),
    "the host bridge returned HTTP 500: no error details",
  )
  assert_eq(
    picker_error_text(
      503, "{\"error\":\"no native folder picker available on this host\"}",
    ),
    "could not open the folder picker: the host bridge returned HTTP 503: no native folder picker available on this host",
  )
  // Mapping never adds a token to the text.
  let message = bridge_error_message(401, "{\"error\":\"unauthorized\"}")
  assert_false(message.contains("Bearer"))
  assert_false(
    picker_error_text(409, "{\"error\":\"a folder picker is already open\"}").contains(
      "Bearer",
    ),
  )
}
