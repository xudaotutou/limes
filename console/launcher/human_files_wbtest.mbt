///|
/// Whitebox tests for human files on the human channel (`human_files.mbt`): attach a
/// staging upload to a running session, conflicts/limits/not-running/bad uploads, name
/// validation, nested names, cleanup, rollback, directory/file modes and listing.

///|
fn hf_rows(home : String, session : String) -> Array[@db.HumanFileRow] raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the control DB: " + error)
  }
  defer db.close()
  match db.list_human_files(session) {
    Ok(rows) => rows
    Err(error) => fail("could not list the human file rows: " + error)
  }
}

///|
async fn hf_stage(
  home : String,
  name : String,
  text : String,
  limits : FileLimits,
) -> UploadInfo {
  fh_stage(home, name, @utf8.encode(text), limits)
}

///|
async test "human files: attach success writes the human channel file, DB row and consumes staging" {
  let home = fh_home("human-files-attach")
  let limits = FileLimits::default()
  let session = "hf-run"
  fh_launch(home, session, false)
  let upload = hf_stage(home, "human-note.txt", "human note", limits)
  let file = match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("attach failed: " + error)
  }
  check(file.id.has_prefix("hf_"), "id prefix: " + file.id)
  @debug.assert_eq(file.id.length(), 27)
  @debug.assert_eq(file.name, "human-note.txt")
  @debug.assert_eq(file.path, "/human/files/human-note.txt")
  @debug.assert_eq(file.bytes, 10L)
  @debug.assert_eq(file.sha256, sha256_hex(b"human note"))
  check(file.created_at > 0L, "created_at set")
  let host = join_path(human_files_dir(home, session), "human-note.txt")
  check(fh_exists(host), "host file exists under human/<session>/files")
  @debug.assert_eq(fh_read_text_file(host), "human note")
  // Staging is consumed; the inbox is untouched (no auto message).
  check(
    !fh_exists(upload_dir(home, upload.upload_id)),
    "staging consumed after a successful attach",
  )
  check(
    !fh_exists(join_path(human_dir(home, session), "inbox.jsonl")),
    "attaching writes no inbox message",
  )
  // The row is in human_files; this is not a source and creates no file facts.
  let rows = hf_rows(home, session)
  @debug.assert_eq(rows.length(), 1)
  @debug.assert_eq(rows[0].id, file.id)
  @debug.assert_eq(rows[0].name, "human-note.txt")
  @debug.assert_eq(rows[0].bytes, 10L)
  @debug.assert_eq(rows[0].sha256, sha256_hex(b"human note"))
  @debug.assert_eq(db_facts_mode(home, session), None)
  @debug.assert_eq(db_source_rows(home, session).length(), 0)
  // Listing returns the same shape in insertion order.
  let listed = match list_human_files(home, session) {
    Ok(value) => value
    Err(error) => fail("list failed: " + error)
  }
  @debug.assert_eq(listed.length(), 1)
  @debug.assert_eq(listed[0], file)
  @debug.assert_eq(list_human_files(home, "no-such-session"), Ok([]))
  cleanup(join_path(home, ".."))
}

///|
async test "human files: nested names, insertion order and an existing human channel directory" {
  let home = fh_home("human-files-nested")
  let limits = FileLimits::default()
  let session = "hf-nested"
  fh_launch(home, session, false)
  // The human channel may already exist with the inbox (created by messages).
  let channel = human_dir(home, session)
  match ensure_human_dir(home, session) {
    Ok(_) => ()
    Err(error) => fail("ensure_human_dir failed: " + error)
  }
  match append_human(channel, "hello") {
    Ok(_) => ()
    Err(error) => fail("append_human failed: " + error)
  }
  let first = hf_stage(home, "top.txt", "top", limits)
  let second = hf_stage(home, "docs/plan.md", "plan", limits)
  let a = match attach_human_file(home, session, first.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("attach first failed: " + error)
  }
  let b = match attach_human_file(home, session, second.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("attach second failed: " + error)
  }
  @debug.assert_eq(a.name, "top.txt")
  @debug.assert_eq(a.path, "/human/files/top.txt")
  @debug.assert_eq(b.name, "docs/plan.md")
  @debug.assert_eq(b.path, "/human/files/docs/plan.md")
  @debug.assert_eq(
    fh_read_text_file(
      join_path(join_path(human_files_dir(home, session), "docs"), "plan.md"),
    ),
    "plan",
  )
  @debug.assert_eq(
    fh_read_text_file(join_path(channel, "inbox.jsonl")),
    "hello\n",
  )
  let listed = match list_human_files(home, session) {
    Ok(value) => value
    Err(error) => fail("list failed: " + error)
  }
  @debug.assert_eq(listed.length(), 2)
  @debug.assert_eq(listed[0].name, "top.txt")
  @debug.assert_eq(listed[1].name, "docs/plan.md")
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "human files: dirs are 0755 and blobs 0644 so the agent can read them" {
  let home = fh_home("human-files-modes")
  let limits = FileLimits::default()
  let session = "hf-mode"
  fh_launch(home, session, false)
  let upload = hf_stage(home, "mode.txt", "mode", limits)
  match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(_) => ()
    Err(error) => fail("attach failed: " + error)
  }
  // The human channel and its files are read by the session's agent, which may run as a
  // different uid under the root bootstrap (the sibling inbox.jsonl is 0644); they must
  // stay traversable/readable, unlike the console's private 0700/0600 state.
  @debug.assert_eq(stat_mode(human_dir(home, session)), Some("755"))
  @debug.assert_eq(stat_mode(human_files_dir(home, session)), Some("755"))
  @debug.assert_eq(
    stat_mode(join_path(human_files_dir(home, session), "mode.txt")),
    Some("644"),
  )
  // Nested names get traversable parents too.
  let nested = hf_stage(home, "docs/deep/mode.txt", "nested", limits)
  match attach_human_file(home, session, nested.upload_id, limits) {
    Ok(_) => ()
    Err(error) => fail("nested attach failed: " + error)
  }
  @debug.assert_eq(
    stat_mode(join_path(human_files_dir(home, session), "docs")),
    Some("755"),
  )
  @debug.assert_eq(
    stat_mode(join_path(human_files_dir(home, session), "docs/deep")),
    Some("755"),
  )
  @debug.assert_eq(
    stat_mode(join_path(human_files_dir(home, session), "docs/deep/mode.txt")),
    Some("644"),
  )
  // A pre-existing human directory keeps its mode: attach never tightens or rewrites the
  // mounted channel directory.
  let pre = "hf-mode-pre"
  fh_launch(home, pre, false)
  fh_mkdir(human_dir(home, pre))
  @fs.chmod(human_dir(home, pre), 0o750) catch {
    _ => ()
  }
  let pre_upload = hf_stage(home, "pre.txt", "pre", limits)
  match attach_human_file(home, pre, pre_upload.upload_id, limits) {
    Ok(_) => ()
    Err(error) => fail("pre-existing channel attach failed: " + error)
  }
  @debug.assert_eq(stat_mode(human_dir(home, pre)), Some("750"))
  @debug.assert_eq(stat_mode(human_files_dir(home, pre)), Some("755"))
  @debug.assert_eq(
    stat_mode(join_path(human_files_dir(home, pre), "pre.txt")),
    Some("644"),
  )
  cleanup(join_path(home, ".."))
}

///|
async test "human files: duplicate name conflicts, keeps staging and leaves the existing file" {
  let home = fh_home("human-files-conflict")
  let limits = FileLimits::default()
  let session = "hf-conflict"
  fh_launch(home, session, false)
  let first = hf_stage(home, "notes.txt", "first", limits)
  let second = hf_stage(home, "notes.txt", "second", limits)
  match attach_human_file(home, session, first.upload_id, limits) {
    Ok(_) => ()
    Err(error) => fail("first attach failed: " + error)
  }
  let error = match attach_human_file(home, session, second.upload_id, limits) {
    Ok(_) => fail("duplicate name should conflict")
    Err(error) => error
  }
  check(is_conflict_error(error), "duplicate conflict marker: " + error)
  @debug.assert_eq(
    error, "conflict: a human file named \"notes.txt\" already exists in this session's human channel",
  )
  @debug.assert_eq(
    fh_read_text_file(join_path(human_files_dir(home, session), "notes.txt")),
    "first",
  )
  @debug.assert_eq(hf_rows(home, session).length(), 1)
  check(
    fh_exists(upload_dir(home, second.upload_id)),
    "failed attach keeps its staging upload",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "human files: count and total-byte limits use the source limits" {
  let home = fh_home("human-files-limits")
  let session = "hf-limits"
  fh_launch(home, session, false)
  // Count limit: one existing file and max_sources = 1. Staging uses the default limits
  // (staged uploads have their own quota); the attach call uses the tighter count limit.
  let stage_limits = FileLimits::default()
  let limits = FileLimits::default()
  limits.max_sources = 1
  let first = hf_stage(home, "one.txt", "1", stage_limits)
  let second = hf_stage(home, "two.txt", "2", stage_limits)
  match attach_human_file(home, session, first.upload_id, limits) {
    Ok(_) => ()
    Err(error) => fail("first attach failed: " + error)
  }
  let count_error = match
    attach_human_file(home, session, second.upload_id, limits) {
    Ok(_) => fail("count limit should conflict")
    Err(error) => error
  }
  check(is_conflict_error(count_error), "count conflict marker: " + count_error)
  @debug.assert_eq(
    count_error, "conflict: this session's human channel already holds 1 files; the limit is 1",
  )
  @debug.assert_eq(hf_rows(home, session).length(), 1)
  check(
    !fh_exists(join_path(human_files_dir(home, session), "two.txt")),
    "over-count file not written",
  )
  check(
    fh_exists(upload_dir(home, second.upload_id)),
    "count refusal keeps staging",
  )

  // Total limit: six bytes per file, ten bytes total; two files would be twelve.
  let session2 = "hf-total"
  fh_launch(home, session2, false)
  let total_limits = FileLimits::default()
  total_limits.max_session_source_bytes = 10L
  let six_a = hf_stage(home, "a.txt", "aaaaaa", stage_limits)
  let six_b = hf_stage(home, "b.txt", "bbbbbb", stage_limits)
  match attach_human_file(home, session2, six_a.upload_id, total_limits) {
    Ok(_) => ()
    Err(error) => fail("first attach failed: " + error)
  }
  let total_error = match
    attach_human_file(home, session2, six_b.upload_id, total_limits) {
    Ok(_) => fail("total limit should be too large")
    Err(error) => error
  }
  check(
    is_too_large_error(total_error),
    "total too-large marker: " + total_error,
  )
  @debug.assert_eq(
    total_error, "too large: this session's human channel would hold 12 bytes; the limit is 10",
  )
  @debug.assert_eq(hf_rows(home, session2).length(), 1)
  check(
    !fh_exists(join_path(human_files_dir(home, session2), "b.txt")),
    "over-total file not written",
  )
  check(
    fh_exists(upload_dir(home, six_b.upload_id)),
    "total refusal keeps staging",
  )

  // Per-file upload limit (limits may be lower at attach than at begin).
  let session3 = "hf-file-limit"
  fh_launch(home, session3, false)
  let loose = FileLimits::default()
  let big = hf_stage(home, "big.txt", "123456", loose)
  let tight = FileLimits::default()
  tight.max_upload_bytes = 5L
  let file_error = match
    attach_human_file(home, session3, big.upload_id, tight) {
    Ok(_) => fail("per-file limit should be too large")
    Err(error) => error
  }
  check(
    is_too_large_error(file_error),
    "per-file too-large marker: " + file_error,
  )
  @debug.assert_eq(
    file_error, "too large: human file \"big.txt\" is 6 bytes; the upload limit is 5 bytes",
  )
  @debug.assert_eq(hf_rows(home, session3).length(), 0)
  check(
    fh_exists(upload_dir(home, big.upload_id)),
    "per-file refusal keeps staging",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "human files: require a running session; a stopped or finished session is refused" {
  let home = fh_home("human-files-not-running")
  let limits = FileLimits::default()
  // Stopped launch record.
  let stopped = "hf-stopped"
  fh_launch(home, stopped, true)
  let up1 = hf_stage(home, "a.txt", "a", limits)
  let error1 = match attach_human_file(home, stopped, up1.upload_id, limits) {
    Ok(_) => fail("stopped session should be refused")
    Err(error) => error
  }
  check(is_human_file_not_running(error1), "not-running marker: " + error1)
  check(
    error1.has_prefix("human files need a running session: "),
    "not-running prefix: " + error1,
  )
  @debug.assert_eq(hf_rows(home, stopped).length(), 0)
  check(
    !fh_exists(join_path(human_files_dir(home, stopped), "a.txt")),
    "not-running attach writes no file",
  )
  check(
    fh_exists(upload_dir(home, up1.upload_id)),
    "not-running refusal keeps staging",
  )
  // Naturally finished session (launch record without stopped_at, terminal meta.json).
  let finished = "hf-finished"
  fh_launch(home, finished, false)
  fh_meta(home, finished, "done")
  let up2 = hf_stage(home, "b.txt", "b", limits)
  let error2 = match attach_human_file(home, finished, up2.upload_id, limits) {
    Ok(_) => fail("finished session should be refused")
    Err(error) => error
  }
  check(
    is_human_file_not_running(error2),
    "finished not-running marker: " + error2,
  )
  @debug.assert_eq(hf_rows(home, finished).length(), 0)
  // No launch record at all is also not running.
  let up3 = hf_stage(home, "c.txt", "c", limits)
  let error3 = match
    attach_human_file(home, "hf-unknown", up3.upload_id, limits) {
    Ok(_) => fail("unknown session should be refused")
    Err(error) => error
  }
  check(is_human_file_not_running(error3), "unknown session marker: " + error3)
  cleanup(join_path(home, ".."))
}

///|
async test "human files: bad uploads, expiry, tampered blob and invalid names are refused" {
  let home = fh_home("human-files-bad-upload")
  let limits = FileLimits::default()
  let session = "hf-bad"
  fh_launch(home, session, false)
  // Unknown and malformed upload ids.
  let unknown = match
    attach_human_file(home, session, "up_" + "0".repeat(24), limits) {
    Ok(_) => fail("unknown upload should fail")
    Err(error) => error
  }
  check(is_not_found_error(unknown), "unknown upload marker: " + unknown)
  check(
    unknown.contains("human file upload"),
    "unknown upload text: " + unknown,
  )
  let malformed = match attach_human_file(home, session, "not-an-id", limits) {
    Ok(_) => fail("malformed upload id should fail")
    Err(error) => error
  }
  check(is_not_found_error(malformed), "malformed upload marker: " + malformed)
  // Pending (not finished) upload.
  let pending = match upload_begin(home, "pending.txt", 3L, None, limits) {
    Ok(value) => value
    Err(error) => fail("upload_begin failed: " + error)
  }
  let pending_error = match
    attach_human_file(home, session, pending.upload_id, limits) {
    Ok(_) => fail("pending upload should fail")
    Err(error) => error
  }
  check(
    pending_error.contains("is not complete yet"),
    "pending upload text: " + pending_error,
  )
  check(
    fh_exists(upload_dir(home, pending.upload_id)),
    "pending refusal keeps staging",
  )
  // Expired upload.
  let expired = hf_stage(home, "expired.txt", "old", limits)
  fh_rewrite_expiry(home, expired.upload_id, 1L)
  let expired_error = match
    attach_human_file(home, session, expired.upload_id, limits) {
    Ok(_) => fail("expired upload should fail")
    Err(error) => error
  }
  check(
    expired_error.contains("has expired"),
    "expired upload text: " + expired_error,
  )
  check(
    fh_exists(upload_dir(home, expired.upload_id)),
    "expired refusal keeps staging",
  )
  // Tampered blob (same size, different bytes): declared hash mismatch.
  let tampered = hf_stage(home, "tampered.txt", "note", limits)
  fh_write_text_file(
    join_path(upload_dir(home, tampered.upload_id), "blob"),
    "nope",
  )
  let tampered_error = match
    attach_human_file(home, session, tampered.upload_id, limits) {
    Ok(_) => fail("tampered blob should conflict")
    Err(error) => error
  }
  check(is_conflict_error(tampered_error), "tampered marker: " + tampered_error)
  @debug.assert_eq(
    tampered_error,
    "conflict: staged upload \"" +
    tampered.upload_id +
    "\" changed after it was finished",
  )
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  check(
    !fh_exists(join_path(human_files_dir(home, session), "tampered.txt")),
    "tampered blob writes no file",
  )
  check(
    fh_exists(upload_dir(home, tampered.upload_id)),
    "tampered refusal keeps staging",
  )
  // A tampered upload name that no longer normalizes is an invalid path (400-style).
  let named = hf_stage(home, "good.txt", "good", limits)
  let bad_meta = "{\"upload_id\":\"" +
    named.upload_id +
    "\",\"name\":\"../escape\",\"size\":4,\"sha256\":\"" +
    sha256_hex(b"good") +
    "\",\"state\":\"complete\",\"bytes\":4,\"created_at\":1,\"expires_at\":9999999999}"
  fh_write_text_file(
    join_path(upload_dir(home, named.upload_id), "meta.json"),
    bad_meta,
  )
  let name_error = match
    attach_human_file(home, session, named.upload_id, limits) {
    Ok(_) => fail("invalid upload name should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(name_error), "invalid name marker: " + name_error)
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  cleanup(join_path(home, ".."))
}

///|
async test "human files: rollback helper removes a written blob and only directories it created" {
  let home = fh_home("human-files-rollback")
  let session = "hf-rollback"
  let human = human_dir(home, session)
  fh_mkdir(human)
  // A pre-existing channel directory (with an inbox) is never removed.
  fh_write_text_file(join_path(human, "inbox.jsonl"), "keep\n")
  let root = human_files_dir(home, session)
  let target = join_path(join_path(root, "docs"), "note.txt")
  fh_write_text_file(target, "written")
  let dirs = [human, root, join_path(root, "docs")]
  let existed = [true, false, false]
  rollback_human_file_write(target, dirs, existed)
  check(!fh_exists(target), "written blob removed")
  check(!fh_exists(root), "created files root pruned when empty")
  check(fh_exists(human), "pre-existing human channel directory kept")
  @debug.assert_eq(fh_read_text_file(join_path(human, "inbox.jsonl")), "keep\n")
  cleanup(join_path(home, ".."))
}

///|
async test "human files: a failed write leaves no blob or empty directories behind" {
  let home = fh_home("human-files-write-fail")
  let limits = FileLimits::default()
  let session = "hf-write-fail"
  fh_launch(home, session, false)
  // A regular file where a parent directory must be makes the write fail after the
  // checks; the rollback must not leave the target or newly created dirs.
  fh_mkdir(human_files_dir(home, session))
  fh_write_text_file(
    join_path(human_files_dir(home, session), "blocker"),
    "not a directory",
  )
  let upload = hf_stage(home, "blocker/child.txt", "child", limits)
  let error = match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(_) => fail("write through a file parent should fail")
    Err(error) => error
  }
  check(is_conflict_error(error), "parent conflict marker: " + error)
  check(
    !fh_exists(join_path(human_files_dir(home, session), "blocker/child.txt")),
    "no blob written through the blocking parent",
  )
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  check(
    fh_exists(upload_dir(home, upload.upload_id)),
    "failed write keeps staging",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "human files: target must not exist even without a DB row (orphan is not overwritten)" {
  let home = fh_home("human-files-orphan")
  let limits = FileLimits::default()
  let session = "hf-orphan"
  fh_launch(home, session, false)
  let target = join_path(human_files_dir(home, session), "orphan.txt")
  fh_write_text_file(target, "existing")
  let upload = hf_stage(home, "orphan.txt", "new", limits)
  let error = match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(_) => fail("an existing target should conflict")
    Err(error) => error
  }
  check(is_conflict_error(error), "orphan conflict marker: " + error)
  @debug.assert_eq(fh_read_text_file(target), "existing")
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  check(
    fh_exists(upload_dir(home, upload.upload_id)),
    "orphan conflict keeps staging",
  )
  cleanup(join_path(home, ".."))
}

///|
/// Windows skip: creating the fixture symlink requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "human files: a target reached through a symlink is never followed or overwritten" {
  let home = fh_home("human-files-symlink")
  let limits = FileLimits::default()
  let session = "hf-symlink"
  fh_launch(home, session, false)
  let outside = join_path(home, "outside.txt")
  fh_write_text_file(outside, "outside")
  let root = human_files_dir(home, session)
  fh_mkdir(root)
  @fs.symlink(target=outside, join_path(root, "link.txt")) catch {
    error => fail("could not create test symlink: " + error.to_string())
  }
  let upload = hf_stage(home, "link.txt", "attack", limits)
  let error = match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(_) => fail("symlink target should conflict")
    Err(error) => error
  }
  check(is_conflict_error(error), "symlink conflict marker: " + error)
  @debug.assert_eq(fh_read_text_file(outside), "outside")
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "human files: a DB insert failure rolls the blob back and keeps staging" {
  let home = fh_home("human-files-db-fail")
  let limits = FileLimits::default()
  let session = "hf-db-fail"
  fh_launch(home, session, false)
  // Create the v2 DB first so the test can install a trigger that aborts inserts.
  match list_human_files(home, session) {
    Ok(_) => ()
    Err(error) => fail("initial list failed: " + error)
  }
  let db_path = join_path(home, @db.control_db_file)
  let script = "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('CREATE TRIGGER block_hf_insert BEFORE INSERT ON human_files BEGIN SELECT RAISE(ABORT, \"blocked human file insert\"); END'); c.commit(); c.close()"
  let installed = match
    run_program(
      "python3",
      ["-c", script, db_path],
      filtered_env(),
      None,
      Some(10000),
    ) {
    Ok(output) => output.exit_code == 0
    Err(_) => false
  }
  check(installed, "could not install the blocking trigger (python3 required)")
  let upload = hf_stage(home, "blocked.txt", "blocked", limits)
  let error = match attach_human_file(home, session, upload.upload_id, limits) {
    Ok(_) => fail("a blocked DB insert should fail the attach")
    Err(error) => error
  }
  check(
    error.contains("could not record the human file"),
    "DB failure error text: " + error,
  )
  let root = human_files_dir(home, session)
  check(
    !fh_exists(join_path(root, "blocked.txt")),
    "written blob rolled back after a DB insert failure",
  )
  check(!fh_exists(root), "created files root pruned after rollback")
  check(
    !fh_exists(human_dir(home, session)),
    "created human channel directory pruned after rollback",
  )
  @debug.assert_eq(hf_rows(home, session).length(), 0)
  check(
    fh_exists(upload_dir(home, upload.upload_id)),
    "DB failure keeps staging for a retry",
  )
  cleanup(join_path(home, ".."))
}
