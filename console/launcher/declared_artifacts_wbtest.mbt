///|
/// Whitebox tests for model-declared artifacts: the optional `<work>/outputs/artifacts.json`
/// manifest read by `snapshot_outputs` (declared replacement/addition, titles, reuse,
/// replacement, history, pinning, tolerant parsing, exclusion and limits).

///|
async fn da_manifest(home : String, session : String, text : String) -> Unit {
  fh_write_text_file(
    join_path(join_path(work_dir(home, session), "outputs"), "artifacts.json"),
    text,
  )
}

///|
async fn da_setup(home : String, session : String) -> String {
  fh_launch(home, session, true)
  fh_mkdir(session_dir_path(home, session))
  let work = work_dir(home, session)
  fh_mkdir(work)
  work
}

///|
fn da_by_path(artifacts : Array[Artifact], path : String) -> Artifact? {
  for artifact in artifacts {
    if artifact.path == path {
      return Some(artifact)
    }
  }
  None
}

///|
fn da_count_path(artifacts : Array[Artifact], path : String) -> Int32 {
  let mut count = 0
  for artifact in artifacts {
    if artifact.path == path {
      count += 1
    }
  }
  count
}

///|
async test "declared artifacts: a declaration under outputs/ replaces the convention entry" {
  let home = fh_home("da-outputs-replace")
  let session = "da-1"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report v1")
  fh_write_text_file(join_path(work, "outputs/other.txt"), "other")
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Final report\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 2)
  @debug.assert_eq(da_count_path(artifacts, "outputs/report.md"), 1)
  let report = match da_by_path(artifacts, "outputs/report.md") {
    Some(value) => value
    None => fail("declared report missing")
  }
  @debug.assert_eq(report.from, "declared")
  @debug.assert_eq(report.title, "Final report")
  @debug.assert_eq(report.sha256, sha256_hex(b"report v1"))
  let other = match da_by_path(artifacts, "outputs/other.txt") {
    Some(value) => value
    None => fail("other output missing")
  }
  @debug.assert_eq(other.from, "outputs")
  @debug.assert_eq(other.title, "other.txt")
  // The manifest itself is never an artifact and is excluded from the outputs collection.
  @debug.assert_eq(da_by_path(artifacts, "outputs/artifacts.json"), None)
  // The snapshot bytes live under files/<session>/artifacts/<aid>/<workspace-relative path>.
  let snapshot = match artifact_path(home, session, report.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("declared snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(
    snapshot,
    join_path(
      join_path(
        join_path(artifacts_root(home, session), report.id),
        "outputs",
      ),
      "report.md",
    ),
  )
  @debug.assert_eq(fh_read_text_file(snapshot), "report v1")
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: a declaration outside outputs/ is an additional artifact" {
  let home = fh_home("da-outside")
  let session = "da-outside"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "analysis/data.csv"), "a,b\n")
  fh_write_text_file(join_path(work, "outputs/report.md"), "report")
  da_manifest(
    home, session, "{\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  // `version` is optional; the declared data.csv is added beside the outputs report.
  @debug.assert_eq(artifacts.length(), 2)
  let data = match da_by_path(artifacts, "analysis/data.csv") {
    Some(value) => value
    None => fail("declared data missing")
  }
  @debug.assert_eq(data.from, "declared")
  @debug.assert_eq(data.title, "data.csv")
  @debug.assert_eq(data.sha256, sha256_hex(b"a,b\n"))
  @debug.assert_eq(data.bytes, 4L)
  let snapshot = match artifact_path(home, session, data.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("declared snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(
    snapshot,
    join_path(
      join_path(
        join_path(artifacts_root(home, session), data.id),
        "analysis",
      ),
      "data.csv",
    ),
  )
  @debug.assert_eq(fh_read_text_file(snapshot), "a,b\n")
  let report = match da_by_path(artifacts, "outputs/report.md") {
    Some(value) => value
    None => fail("outputs report missing")
  }
  @debug.assert_eq(report.from, "outputs")
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: titles are trimmed, default to the basename and cap at 200 bytes" {
  let home = fh_home("da-titles")
  let session = "da-titles"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "analysis/trim.csv"), "trim")
  fh_write_text_file(join_path(work, "analysis/empty.csv"), "empty")
  fh_write_text_file(join_path(work, "analysis/null.csv"), "null")
  fh_write_text_file(join_path(work, "analysis/ok200.csv"), "ok200")
  fh_write_text_file(join_path(work, "analysis/long.csv"), "long")
  let ok200 = "t".repeat(200)
  let long201 = "t".repeat(201)
  let manifest = "{\"version\":1,\"artifacts\":[" +
    "{\"path\":\"analysis/trim.csv\",\"title\":\"  Spaced title  \"}," +
    "{\"path\":\"analysis/empty.csv\",\"title\":\"   \"}," +
    "{\"path\":\"analysis/null.csv\",\"title\":null}," +
    "{\"path\":\"analysis/ok200.csv\",\"title\":\"" +
    ok200 +
    "\"}," +
    "{\"path\":\"analysis/long.csv\",\"title\":\"" +
    long201 +
    "\"}]}"
  da_manifest(home, session, manifest)
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  let trimmed = match da_by_path(artifacts, "analysis/trim.csv") {
    Some(value) => value
    None => fail("trimmed artifact missing")
  }
  @debug.assert_eq(trimmed.title, "Spaced title")
  let empty = match da_by_path(artifacts, "analysis/empty.csv") {
    Some(value) => value
    None => fail("empty-title artifact missing")
  }
  @debug.assert_eq(empty.title, "empty.csv")
  let null_title = match da_by_path(artifacts, "analysis/null.csv") {
    Some(value) => value
    None => fail("null-title artifact missing")
  }
  @debug.assert_eq(null_title.title, "null.csv")
  let accepted = match da_by_path(artifacts, "analysis/ok200.csv") {
    Some(value) => value
    None => fail("200-byte title artifact missing")
  }
  @debug.assert_eq(accepted.title, ok200)
  // A title over 200 bytes skips the whole entry (tolerant).
  @debug.assert_eq(da_by_path(artifacts, "analysis/long.csv"), None)
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: malformed manifests are ignored tolerantly" {
  let home = fh_home("da-malformed")
  let session = "da-malformed"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report")
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data")
  // Whole-manifest or entry-level invalidity must be ignored without failing; the
  // outputs report still snapshots as an ordinary output and no declared row appears.
  let manifests = [
    "not json at all", "[]", "{\"artifacts\":{}}", "{\"artifacts\":\"nope\"}", "{\"version\":2,\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}",
    "{\"version\":\"1\",\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}", "{\"version\":null,\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}",
    "{\"version\":1,\"artifacts\":[{\"path\":7}]}", "{\"version\":1,\"artifacts\":[\"analysis/data.csv\"]}",
    "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/data.csv\",\"title\":7}]}",
    "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/data.csv\",\"title\":true}]}",
    "{\"version\":1,\"artifacts\":[{\"title\":\"no path\"}]}",
  ]
  for manifest in manifests {
    da_manifest(home, session, manifest)
    let artifacts = match
      snapshot_outputs(home, session, FileLimits::default()) {
      Ok(value) => value
      Err(error) => fail("malformed manifest must not fail: " + error)
    }
    @debug.assert_eq(da_by_path(artifacts, "analysis/data.csv"), None)
    let report = match da_by_path(artifacts, "outputs/report.md") {
      Some(value) => value
      None => fail("outputs report missing for manifest " + manifest)
    }
    @debug.assert_eq(report.from, "outputs")
    @debug.assert_eq(report.title, "report.md")
  }
  // A malformed entry is skipped while a valid sibling entry in the same manifest works.
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":7},{\"path\":\"analysis/data.csv\",\"title\":\"Data\"},{\"title\":\"no path\"}]}",
  )
  let mixed = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("mixed manifest must not fail: " + error)
  }
  let data = match da_by_path(mixed, "analysis/data.csv") {
    Some(value) => value
    None => fail("valid entry beside malformed siblings missing")
  }
  @debug.assert_eq(data.from, "declared")
  @debug.assert_eq(data.title, "Data")
  cleanup(join_path(home, ".."))
}

///|
/// Windows skip: creating the fixture symlink requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "declared artifacts: missing, symlink, directory and outside paths are skipped" {
  let home = fh_home("da-skip-paths")
  let session = "da-skip"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "real.txt"), "real")
  fh_write_text_file(join_path(work, "analysis/ok.txt"), "ok")
  @fs.symlink(target=join_path(work, "real.txt"), join_path(work, "link.txt")) catch {
    error => fail("could not create symlink: " + error.to_string())
  }
  fh_mkdir(join_path(work, "analysis/dir"))
  // Ensure the manifest exists before declaring itself; then declare a mix of bad paths.
  da_manifest(
    home,
    session,
    "{\"version\":1,\"artifacts\":[" +
    "{\"path\":\"missing.txt\"}," +
    "{\"path\":\"link.txt\"}," +
    "{\"path\":\"analysis/dir\"}," +
    "{\"path\":\"../outside.txt\"}," +
    "{\"path\":\"/etc/passwd\"}," +
    "{\"path\":\"outputs/artifacts.json\"}," +
    "{\"path\":\"analysis/ok.txt\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 1)
  @debug.assert_eq(artifacts[0].path, "analysis/ok.txt")
  @debug.assert_eq(artifacts[0].from, "declared")
  // The manifest was read as an ordinary output? No: it is excluded and not declared.
  @debug.assert_eq(da_by_path(artifacts, "outputs/artifacts.json"), None)
  @debug.assert_eq(da_by_path(artifacts, "link.txt"), None)
  @debug.assert_eq(da_by_path(artifacts, "missing.txt"), None)
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: duplicate paths keep the first valid declaration" {
  let home = fh_home("da-duplicates")
  let session = "da-dup"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report")
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data")
  fh_write_text_file(join_path(work, "analysis/second.csv"), "second")
  da_manifest(
    home,
    session,
    "{\"version\":1,\"artifacts\":[" +
    "{\"path\":\"outputs/report.md\",\"title\":\"First title\"}," +
    "{\"path\":\"outputs/report.md\",\"title\":\"Second title\"}," +
    "{\"path\":\"analysis/data.csv\",\"title\":\"First data\"}," +
    "{\"path\":\"analysis/second.csv\",\"title\":\"Second file\"}," +
    "{\"path\":\"analysis/data.csv\",\"title\":\"Second data\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 3)
  @debug.assert_eq(da_count_path(artifacts, "outputs/report.md"), 1)
  @debug.assert_eq(da_count_path(artifacts, "analysis/data.csv"), 1)
  let report = match da_by_path(artifacts, "outputs/report.md") {
    Some(value) => value
    None => fail("report missing")
  }
  @debug.assert_eq(report.title, "First title")
  @debug.assert_eq(report.from, "declared")
  let data = match da_by_path(artifacts, "analysis/data.csv") {
    Some(value) => value
    None => fail("data missing")
  }
  @debug.assert_eq(data.title, "First data")
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: the manifest itself is excluded from outputs" {
  let home = fh_home("da-manifest-excluded")
  let session = "da-excluded"
  let work = da_setup(home, session)
  fh_mkdir(join_path(work, "outputs"))
  // Only the manifest is under outputs/: zero artifacts, and a manifest that declares
  // itself adds nothing.
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/artifacts.json\",\"title\":\"self\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 0)
  // A directory named artifacts.json under outputs/ is excluded from the outputs walk too.
  @fs.remove(join_path(work, "outputs/artifacts.json")) catch {
    _ => ()
  }
  fh_mkdir(join_path(work, "outputs/artifacts.json"))
  fh_write_text_file(
    join_path(work, "outputs/artifacts.json/inside.txt"),
    "inside",
  )
  fh_write_text_file(join_path(work, "outputs/real.txt"), "real")
  let second = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(second.length(), 1)
  @debug.assert_eq(second[0].path, "outputs/real.txt")
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: same sha reuses the id and updates from/title; changed sha replaces" {
  let home = fh_home("da-reuse")
  let session = "da-reuse"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report v1")
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data v1")
  let limits = FileLimits::default()
  // First snapshot: outputs convention only.
  let first = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(first.length(), 1)
  let report_id = first[0].id
  @debug.assert_eq(first[0].from, "outputs")
  @debug.assert_eq(first[0].title, "report.md")
  let first_report_created = first[0].created_at

  // Declare outputs/report.md with the same bytes: same id, from/title updated in place.
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Declared report\"},{\"path\":\"analysis/data.csv\",\"title\":\"Data\"}]}",
  )
  let second = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(second.length(), 2)
  let report = match da_by_path(second, "outputs/report.md") {
    Some(value) => value
    None => fail("report missing")
  }
  @debug.assert_eq(report.id, report_id)
  @debug.assert_eq(report.from, "declared")
  @debug.assert_eq(report.title, "Declared report")
  @debug.assert_eq(report.created_at, first_report_created)
  let data_id = match da_by_path(second, "analysis/data.csv") {
    Some(value) => value.id
    None => fail("declared data missing")
  }
  let data_snapshot = join_path(
    join_path(
      join_path(artifacts_root(home, session), data_id),
      "analysis",
    ),
    "data.csv",
  )
  @debug.assert_eq(fh_read_text_file(data_snapshot), "data v1")

  // Same bytes, new title: the id stays, the title changes.
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Renamed report\"},{\"path\":\"analysis/data.csv\",\"title\":\"Data\"}]}",
  )
  let renamed = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  let renamed_report = match da_by_path(renamed, "outputs/report.md") {
    Some(value) => value
    None => fail("report missing")
  }
  @debug.assert_eq(renamed_report.id, report_id)
  @debug.assert_eq(renamed_report.title, "Renamed report")

  // Changed bytes: new id, old snapshot directory removed, entry replaced.
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data v2")
  let changed = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  let new_data = match da_by_path(changed, "analysis/data.csv") {
    Some(value) => value
    None => fail("changed data missing")
  }
  check(new_data.id != data_id, "changed declared file gets a new id")
  @debug.assert_eq(new_data.title, "Data")
  @debug.assert_eq(new_data.from, "declared")
  check(
    !fh_exists(join_path(artifacts_root(home, session), data_id)),
    "old declared snapshot directory removed",
  )
  @debug.assert_eq(artifact_path(home, session, data_id), Ok(None))
  let new_data_snapshot = match artifact_path(home, session, new_data.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("new declared snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(fh_read_text_file(new_data_snapshot), "data v2")

  // Declared under outputs no longer declared: it falls back to the outputs entry, keeps
  // the same id for the same bytes, and gets the basename title back.
  fh_write_text_file(join_path(work, "outputs/report.md"), "report v1")
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/data.csv\",\"title\":\"Data\"}]}",
  )
  let fallback = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  let fallback_report = match da_by_path(fallback, "outputs/report.md") {
    Some(value) => value
    None => fail("fallback report missing")
  }
  @debug.assert_eq(fallback_report.id, report_id)
  @debug.assert_eq(fallback_report.from, "outputs")
  @debug.assert_eq(fallback_report.title, "report.md")

  // Removing a declaration keeps the old artifact as history (the file still exists).
  @fs.remove(join_path(work, "outputs/artifacts.json")) catch {
    _ => ()
  }
  let history = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  let kept_data = match da_by_path(history, "analysis/data.csv") {
    Some(value) => value
    None => fail("removed declaration must keep history")
  }
  @debug.assert_eq(kept_data.id, new_data.id)
  @debug.assert_eq(kept_data.from, "declared")
  check(
    kept_data.path == "analysis/data.csv" &&
    artifact_path(home, session, kept_data.id) is Ok(Some(_)),
    "history snapshot still readable",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: pinned artifacts are always kept and can coexist with a declaration" {
  let home = fh_home("da-pinned")
  let session = "da-pinned"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report")
  fh_write_text_file(join_path(work, "notes.txt"), "notes")
  let limits = FileLimits::default()
  let (pinned, _) = match
    pin_artifact(home, session, "notes.txt", None, limits) {
    Ok(value) => value
    Err(error) => fail("pin failed: " + error)
  }
  let (pinned_report, _) = match
    pin_artifact(
      home,
      session,
      "outputs/report.md",
      Some("Pinned copy"),
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("pin report failed: " + error)
  }
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Declared report\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  // Pinned notes, pinned report and the declared report for the same path.
  @debug.assert_eq(artifacts.length(), 3)
  let pinned_notes = match da_by_path(artifacts, "notes.txt") {
    Some(value) => value
    None => fail("pinned notes missing")
  }
  @debug.assert_eq(pinned_notes.id, pinned.id)
  @debug.assert_eq(pinned_notes.from, "pinned")
  @debug.assert_eq(da_count_path(artifacts, "outputs/report.md"), 2)
  let mut declared_report = false
  let mut pinned_entry = false
  for artifact in artifacts {
    if artifact.path == "outputs/report.md" && artifact.from == "declared" {
      declared_report = artifact.title == "Declared report"
    }
    if artifact.path == "outputs/report.md" && artifact.from == "pinned" {
      pinned_entry = artifact.id == pinned_report.id
    }
  }
  check(declared_report, "declared report present beside the pinned copy")
  check(pinned_entry, "pinned report kept")
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: per-file limits keep the outputs message and use the declared message" {
  let home = fh_home("da-too-large")
  let limits = FileLimits::default()
  limits.max_artifact_bytes = 5L
  // Convention output too large: the existing outputs message.
  let out_session = "da-big-out"
  let out_work = da_setup(home, out_session)
  fh_write_text_file(join_path(out_work, "outputs/big.txt"), "123456")
  let out_error = match snapshot_outputs(home, out_session, limits) {
    Ok(_) => fail("oversize output should fail")
    Err(error) => error
  }
  check(is_too_large_error(out_error), "output too-large marker: " + out_error)
  @debug.assert_eq(
    out_error, "too large: output \"outputs/big.txt\" is 6 bytes; the artifact limit is 5 bytes",
  )
  // Declared file outside outputs too large: the declared `artifact` message.
  let dec_session = "da-big-dec"
  let dec_work = da_setup(home, dec_session)
  fh_write_text_file(join_path(dec_work, "analysis/big.csv"), "123456")
  da_manifest(
    home, dec_session, "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/big.csv\"}]}",
  )
  let dec_error = match snapshot_outputs(home, dec_session, limits) {
    Ok(_) => fail("oversize declared file should fail")
    Err(error) => error
  }
  check(
    is_too_large_error(dec_error),
    "declared too-large marker: " + dec_error,
  )
  @debug.assert_eq(
    dec_error, "too large: artifact \"analysis/big.csv\" is 6 bytes; the artifact limit is 5 bytes",
  )
  // A declared path under outputs/ uses the declared message too (declared wins).
  let mix_session = "da-big-mix"
  let mix_work = da_setup(home, mix_session)
  fh_write_text_file(join_path(mix_work, "outputs/report.md"), "123456")
  da_manifest(
    home, mix_session, "{\"version\":1,\"artifacts\":[{\"path\":\"outputs/report.md\",\"title\":\"Big\"}]}",
  )
  let mix_error = match snapshot_outputs(home, mix_session, limits) {
    Ok(_) => fail("oversize declared output should fail")
    Err(error) => error
  }
  @debug.assert_eq(
    mix_error, "too large: artifact \"outputs/report.md\" is 6 bytes; the artifact limit is 5 bytes",
  )
  // A failed snapshot writes no rows and leaves no snapshot directories.
  @debug.assert_eq(db_artifact_rows(home, out_session).length(), 0)
  @debug.assert_eq(db_artifact_rows(home, dec_session).length(), 0)
  @debug.assert_eq(db_artifact_rows(home, mix_session).length(), 0)
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: declarations are capped at max_artifacts and the final count limit applies" {
  let home = fh_home("da-count-limit")
  let session = "da-count"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "a.txt"), "a")
  fh_write_text_file(join_path(work, "b.txt"), "b")
  fh_write_text_file(join_path(work, "c.txt"), "c")
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"a.txt\"},{\"path\":\"b.txt\"},{\"path\":\"c.txt\"}]}",
  )
  let limits = FileLimits::default()
  limits.max_artifacts = 2
  let artifacts = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  // The manifest is capped at max_artifacts: the first two declarations are kept, the
  // third is ignored; the final count is within the limit so no conflict.
  @debug.assert_eq(artifacts.length(), 2)
  @debug.assert_eq(da_by_path(artifacts, "a.txt") is Some(_), true)
  @debug.assert_eq(da_by_path(artifacts, "b.txt") is Some(_), true)
  @debug.assert_eq(da_by_path(artifacts, "c.txt"), None)

  // Declarations plus a non-declared output exceed the limit: the existing conflict.
  let session2 = "da-count2"
  let work2 = da_setup(home, session2)
  fh_write_text_file(join_path(work2, "a.txt"), "a")
  fh_write_text_file(join_path(work2, "b.txt"), "b")
  fh_write_text_file(join_path(work2, "outputs/extra.txt"), "extra")
  da_manifest(
    home, session2, "{\"version\":1,\"artifacts\":[{\"path\":\"a.txt\"},{\"path\":\"b.txt\"}]}",
  )
  let error = match snapshot_outputs(home, session2, limits) {
    Ok(_) => fail("final count over the limit should conflict")
    Err(error) => error
  }
  check(is_conflict_error(error), "count conflict marker: " + error)
  @debug.assert_eq(
    error, "conflict: this snapshot would create 3 artifacts; the limit is 2",
  )
  @debug.assert_eq(db_artifact_rows(home, session2).length(), 0)
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: the manifest size cap is 256 KiB and a larger manifest is ignored" {
  let home = fh_home("da-manifest-size")
  let base = "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}"
  let base_len = base.length()
  // Exactly 256 KiB (262144 bytes) with trailing whitespace: accepted.
  let session = "da-size-ok"
  let work = da_setup(home, session)
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data")
  let at_cap = base + " ".repeat(262144 - base_len)
  @debug.assert_eq(at_cap.length(), 262144)
  da_manifest(home, session, at_cap)
  let accepted = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(accepted.length(), 1)
  @debug.assert_eq(accepted[0].path, "analysis/data.csv")
  @debug.assert_eq(accepted[0].from, "declared")
  // One byte over in a fresh session: the declarations are ignored (no error, no rows).
  let over_session = "da-size-over"
  let over_work = da_setup(home, over_session)
  fh_write_text_file(join_path(over_work, "analysis/data.csv"), "data")
  da_manifest(home, over_session, base + " ".repeat(262145 - base_len))
  let ignored = match
    snapshot_outputs(home, over_session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("oversize manifest must be ignored, not fail: " + error)
  }
  @debug.assert_eq(ignored.length(), 0)
  @debug.assert_eq(db_artifact_rows(home, over_session).length(), 0)
  cleanup(join_path(home, ".."))
}

///|
async test "declared artifacts: a running session is not snapshotted and its manifest is not read" {
  let home = fh_home("da-running")
  let session = "da-running"
  let work = work_dir(home, session)
  fh_launch(home, session, false)
  fh_mkdir(session_dir_path(home, session))
  fh_write_text_file(join_path(work, "analysis/data.csv"), "data")
  da_manifest(
    home, session, "{\"version\":1,\"artifacts\":[{\"path\":\"analysis/data.csv\"}]}",
  )
  let artifacts = match snapshot_outputs(home, session, FileLimits::default()) {
    Ok(value) => value
    Err(error) => fail("running snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 0)
  @debug.assert_eq(db_artifact_rows(home, session).length(), 0)
  @debug.assert_eq(
    artifact_path(home, session, "art_" + "0".repeat(24)),
    Ok(None),
  )
  cleanup(join_path(home, ".."))
}
