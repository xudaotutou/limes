///|
/// Whitebox tests for the durable secret store (ADR 0037 Phase 2/3): the read/health tests
/// moved from `console/core/secrets_test.mbt` with the read implementation (id validation,
/// missing/symlink/non-regular/no-dir health, verbatim reads, and error sentences that
/// never expose the value; the stable missing/symlink/non-regular errors omit the
/// value-file path, while directory setup errors quote the configured directory) plus the
/// write/delete tests moved from
/// `console/launcher/secrets_wbtest.mbt` (exact bytes, private 0600/0700 modes, atomic
/// replacement, invalid-id traversal refusal, symlink refusal, idempotent delete and the
/// stable error sentences).

///|
#cfg(all(target="native", not(platform="windows")))
#borrow(target, path)
extern "C" fn secret_store_symlink(target : Bytes, path : Bytes) -> Int32 = "symlink"

///|
#cfg(all(target="native", not(platform="windows")))
fn secret_store_c_string(text : String) -> Bytes {
  @utf8.encode(text + "\u{0}")
}

///|
/// The permission bits of `path` as `stat -c %a` prints them ("600"/"700"). The async
/// filesystem exposes no mode getter, so the test asks the system (test tooling only; the
/// same approach as `console/db/test_support_wbtest.mbt`).
#cfg(not(platform="windows"))
async fn secret_store_mode(path : String) -> String {
  let result = @process.run(
    "stat",
    ["-c", "%a", path],
    inherit_env=true,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    error => fail("could not stat " + path + ": " + error.to_string())
  }
  if result.exit_code != 0 {
    fail(
      "stat failed for " +
      path +
      ": " +
      @utf8.decode_lossy(result.stderr_binary()),
    )
  }
  @utf8.decode_lossy(result.stdout_binary()).trim().to_owned()
}

///|
test "secret store: health reports missing/non-regular/no-dir and read validates the id" {
  let root = fixture_root("secrets")
  defer cleanup_tree(root)
  let dir = root + "/secrets"
  ensure_dir(dir)
  let id = "sec_" + "000000000000000000000001"
  let dir_id = "sec_" + "000000000000000000000002"

  // Missing file: health `missing`, read fails without naming a value or the store path.
  assert_eq(secret_health(dir, id), "missing")
  match secret_read_sync(dir, id) {
    Ok(_) => fail("a missing secret must not read")
    Err(error) => {
      assert_true(error.contains("is not set"), msg=error)
      assert_true(
        !error.contains(dir),
        msg="read error must not expose the store path: " + error,
      )
    }
  }

  // Invalid ids are refused before a path is formed, whatever exists on disk.
  assert_eq(secret_health(dir, "sec_short"), "invalid-id")
  assert_eq(secret_health(dir, "sec_00000000000000000000000g"), "invalid-id")
  assert_eq(secret_health(dir, "sec_00000000000000000000000"), "invalid-id")
  assert_eq(secret_health(dir, "../escape"), "invalid-id")
  match secret_read_sync(dir, "../escape") {
    Ok(_) => fail("an invalid id must not read")
    Err(error) => {
      assert_true(error.contains("invalid secret id"), msg=error)
      assert_true(
        !error.contains(root),
        msg="invalid-id error must not expose the store path: " + error,
      )
    }
  }

  // A directory with the id's name is not a regular file.
  ensure_dir(dir + "/" + dir_id)
  assert_eq(secret_health(dir, dir_id), "not-regular")
  match secret_read_sync(dir, dir_id) {
    Ok(_) => fail("a directory must not read as a secret")
    Err(error) => {
      assert_true(error.contains("not a regular file"), msg=error)
      assert_true(
        !error.contains(root),
        msg="not-regular error must not expose the store path: " + error,
      )
    }
  }

  // A regular file is `ok` and read returns its bytes verbatim. A trailing separator on the
  // store directory forms the same path.
  write_fixture(root, "secrets/" + id, "  value-with-spaces\n")
  assert_eq(secret_health(dir, id), "ok")
  assert_eq(secret_health(dir + "/", id), "ok")
  match secret_read_sync(dir, id) {
    Ok(value) => assert_eq(value, "  value-with-spaces\n")
    Err(error) => fail("read: " + error)
  }
  match secret_read_sync(dir + "/", id) {
    Ok(value) => assert_eq(value, "  value-with-spaces\n")
    Err(error) => fail("read with trailing separator: " + error)
  }

  // No secrets directory: health `no-dir`; read names the env var and no path.
  assert_eq(secret_health("", id), "no-dir")
  assert_eq(secret_health("   ", id), "no-dir")
  match secret_read_sync("", id) {
    Ok(_) => fail("an empty secrets dir must not read")
    Err(error) => {
      assert_true(error.contains("LIMES_CONSOLE_SECRETS_DIR"), msg=error)
      assert_true(
        !error.contains(root),
        msg="no-dir error must not expose a path: " + error,
      )
    }
  }
}

///|
#cfg(all(target="native", not(platform="windows")))
test "secret store: a symlink is refused without reading its target" {
  let root = fixture_root("secrets-symlink")
  let dir = root + "/secrets"
  let id = "sec_" + "000000000000000000000001"
  let link = dir + "/" + id
  // A dangling symlink is invisible to cleanup_tree (path_exists follows it), so unlink it
  // explicitly before the root walk; this also clears a stale link from a failed run.
  defer {
    @fs.remove_file(link) catch {
      _ => ()
    }
    cleanup_tree(root)
  }
  @fs.remove_file(link) catch {
    _ => ()
  }
  ensure_dir(dir)
  let target = root + "/outside-value"
  write_fixture(root, "outside-value", "SECRET-VALUE-SENTINEL\n")
  let rc = secret_store_symlink(
    secret_store_c_string(target),
    secret_store_c_string(link),
  )
  if rc != 0 {
    fail("could not create symlink: " + rc.to_string())
  }
  assert_eq(secret_health(dir, id), "symlink")
  match secret_read_sync(dir, id) {
    Ok(value) => fail("a symlink must not read: " + value)
    Err(error) => {
      assert_true(error.contains("is a symlink"), msg=error)
      assert_true(
        !error.contains("SECRET-VALUE-SENTINEL"),
        msg="symlink error must not expose the value: " + error,
      )
      assert_true(
        !error.contains(root) && !error.contains(target),
        msg="symlink error must not expose a path: " + error,
      )
    }
  }
}

///|
#cfg(not(platform="windows"))
async test "secrets: write, read, replace and delete use private modes and exact bytes" {
  let root = fixture_root("secrets-write")
  defer cleanup_tree(root)
  let dir = root + "/config/secrets"
  let id = "sec_" + "0000000000000000000000a1"
  // Public id shape constants and validation agree with the contract.
  assert_eq(secret_id_prefix, "sec_")
  assert_eq(secret_id_length, 28)
  assert_eq(is_secret_id(id), true)
  assert_eq(id.length(), secret_id_length)
  // An existing directory is tightened to 0700, and the file is 0600.
  ensure_dir(dir)
  @afs.chmod(dir, 0o755) catch {
    error => fail("chmod dir: " + error.to_string())
  }
  assert_eq(secret_store_mode(dir), "755")
  match secret_write(dir, id, "  value with spaces\nsecond line  ") {
    Ok(_) => ()
    Err(error) => fail("secret_write failed: " + error)
  }
  assert_eq(secret_store_mode(dir), "700")
  let path = dir + "/" + id
  assert_eq(secret_store_mode(path), "600")
  assert_eq(secret_health(dir, id), "ok")
  match secret_read_sync(dir, id) {
    Ok(value) => assert_eq(value, "  value with spaces\nsecond line  ")
    Err(error) => fail("secret_read_sync failed: " + error)
  }
  // A replace overwrites the exact value, keeps the private modes and leaves no temp file.
  match secret_write(dir, id, "rotated") {
    Ok(_) => ()
    Err(error) => fail("secret_write replace failed: " + error)
  }
  assert_eq(secret_store_mode(path), "600")
  assert_eq(secret_health(dir, id), "ok")
  match secret_read_sync(dir, id) {
    Ok(value) => assert_eq(value, "rotated")
    Err(error) => fail("secret_read_sync after replace failed: " + error)
  }
  assert_eq(list_dir_sorted(dir), [id])
  // Delete is idempotent: the first call removes it, the second is still Ok.
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("secret_delete failed: " + error)
  }
  assert_eq(@fs.path_exists(path), false)
  assert_eq(secret_health(dir, id), "missing")
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("second secret_delete must be idempotent: " + error)
  }
  // Reading a missing secret is a clear error naming the id, never a value or the value-file path.
  match secret_read_sync(dir, id) {
    Ok(_) => fail("reading a deleted secret must fail")
    Err(error) => {
      assert_true(error.contains(id), msg=error)
      assert_true(error.contains("not set"), msg=error)
      assert_true(
        !error.contains(root),
        msg="read error must not expose a path: " + error,
      )
    }
  }
  // A missing nested directory is created recursively at 0700, and a fresh value is 0600.
  let created_dir = root + "/fresh/config/secrets"
  let fresh_id = "sec_" + "0000000000000000000000a2"
  match secret_write(created_dir, fresh_id, "fresh") {
    Ok(_) => ()
    Err(error) => fail("secret_write into a missing directory failed: " + error)
  }
  assert_eq(secret_store_mode(created_dir), "700")
  assert_eq(secret_store_mode(created_dir + "/" + fresh_id), "600")
  match secret_read_sync(created_dir, fresh_id) {
    Ok(value) => assert_eq(value, "fresh")
    Err(error) => fail("secret_read_sync of the fresh secret failed: " + error)
  }
}

///|
#cfg(not(platform="windows"))
async test "secrets: invalid ids are refused before any path is formed" {
  let root = fixture_root("secrets-ids")
  defer cleanup_tree(root)
  let dir = root + "/config/secrets"
  let outside = root + "/outside"
  write_fixture(root, "outside", "do-not-touch")
  let bad_ids : Array[String] = [
    "", "sec_", "sec_123", "sec_0123456789abcdef012345678", // 23 hex
     "sec_0123456789abcdef0123456789", // 25 hex
     "sec_0123456789ABCDEF01234567", // upper-case hex
     "sec_0123456789abcdef0123456g", // non-hex
     "../outside", "sec_0123456789abcdef01234567/..", "sec_/0123456789abcdef0123456",
    "sec_0123456789abcdef01234567\n",
  ]
  for bad in bad_ids {
    assert_eq(is_secret_id(bad), false)
    match secret_write(dir, bad, "x") {
      Ok(_) =>
        fail(
          "secret_write accepted invalid id " + secret_store_debug_quote(bad),
        )
      Err(error) => {
        assert_true(error.contains("invalid secret id"), msg=error)
        assert_true(error.contains("could not write the secret"), msg=error)
      }
    }
    match secret_read_sync(dir, bad) {
      Ok(_) =>
        fail(
          "secret_read_sync accepted invalid id " +
          secret_store_debug_quote(bad),
        )
      Err(error) => assert_true(error.contains("invalid secret id"), msg=error)
    }
    match secret_delete(dir, bad) {
      Ok(_) =>
        fail(
          "secret_delete accepted invalid id " + secret_store_debug_quote(bad),
        )
      Err(error) => {
        assert_true(error.contains("invalid secret id"), msg=error)
        assert_true(error.contains("could not delete the secret"), msg=error)
      }
    }
  }
  // The exact sentences match the pre-move launcher contract, including Rust-Debug quoting
  // of the id (a newline becomes `\n` inside the quoted id, never a raw newline).
  let traversal = "../outside"
  match secret_write(dir, traversal, "x") {
    Ok(_) => fail("secret_write accepted traversal")
    Err(error) =>
      assert_eq(
        error, "could not write the secret: invalid secret id \"../outside\"; a secret id is `sec_` followed by 24 lower-case hex characters",
      )
  }
  match secret_read_sync(dir, traversal) {
    Ok(_) => fail("secret_read_sync accepted traversal")
    Err(error) =>
      assert_eq(
        error, "invalid secret id \"../outside\" (expected sec_ followed by 24 lower-case hex characters)",
      )
  }
  match secret_delete(dir, traversal) {
    Ok(_) => fail("secret_delete accepted traversal")
    Err(error) =>
      assert_eq(
        error, "could not delete the secret: invalid secret id \"../outside\"; a secret id is `sec_` followed by 24 lower-case hex characters",
      )
  }
  let newline_bad = "sec_0123456789abcdef01234567\n"
  match secret_write(dir, newline_bad, "x") {
    Ok(_) => fail("secret_write accepted a newline id")
    Err(error) =>
      assert_eq(
        error, "could not write the secret: invalid secret id \"sec_0123456789abcdef01234567\\n\"; a secret id is `sec_` followed by 24 lower-case hex characters",
      )
  }
  // Nothing was created or removed outside the store.
  assert_eq(read_fixture(outside), b"do-not-touch")
  assert_eq(@fs.path_exists(dir), false)
}

///|
#cfg(not(platform="windows"))
async test "secrets: symlinked directories and secret files are refused" {
  let root = fixture_root("secrets-links")
  let real_dir = root + "/real-secrets"
  let link_dir = root + "/link-secrets"
  ensure_dir(real_dir)
  @afs.symlink(target=real_dir, link_dir) catch {
    error => fail("symlink dir: " + error.to_string())
  }
  // cleanup_tree follows symlinked directories through its is_dir/read_dir checks, so unlink
  // the directory link before walking the root; the same defer clears stale links.
  defer {
    @fs.remove_file(link_dir) catch {
      _ => ()
    }
    cleanup_tree(root)
  }
  let id = "sec_" + "0000000000000000000000b2"
  match secret_write(link_dir, id, "x") {
    Ok(_) => fail("a symlinked secret directory must be refused")
    Err(error) =>
      assert_eq(
        error,
        "refusing to use the console secret directory " +
        secret_store_debug_quote(link_dir) +
        ": it is a symlink, not a directory",
      )
  }
  assert_eq(@fs.path_exists(real_dir + "/" + id), false)
  assert_eq(list_dir_sorted(real_dir), [])

  // A symlink at the secret path is never read and never followed.
  let dir = root + "/config/secrets"
  ensure_dir(dir)
  let target = root + "/target.txt"
  write_fixture(root, "target.txt", "target-secret")
  let link = dir + "/" + id
  @afs.symlink(target~, link) catch {
    error => fail("symlink secret: " + error.to_string())
  }
  assert_eq(secret_health(dir, id), "symlink")
  match secret_read_sync(dir, id) {
    Ok(_) => fail("a symlinked secret must not be read")
    Err(error) => {
      assert_eq(
        error,
        "refusing to read the secret " +
        secret_store_debug_quote(id) +
        ": the value file is a symlink",
      )
      assert_true(
        !error.contains("target-secret") && !error.contains(root),
        msg="symlink read error must not expose the value or a path: " + error,
      )
    }
  }
  // Delete unlinks the symlink itself and never the target.
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("secret_delete of a symlink failed: " + error)
  }
  assert_eq(@fs.path_exists(link), false)
  assert_eq(read_fixture(target), b"target-secret")
}

///|
#cfg(not(platform="windows"))
async test "secrets: an empty directory is refused and a non-directory is not replaced" {
  let root = fixture_root("secrets-dir")
  defer cleanup_tree(root)
  let id = "sec_" + "0000000000000000000000c3"
  match secret_write("", id, "x") {
    Ok(_) => fail("an empty secret directory must be refused")
    Err(error) =>
      assert_eq(
        error, "the console secret directory is empty; set LIMES_CONSOLE_SECRETS_DIR (or run setup/start to create <config>/secrets)",
      )
  }
  let file_as_dir = root + "/not-a-dir"
  write_fixture(root, "not-a-dir", "x")
  match secret_write(file_as_dir, id, "x") {
    Ok(_) => fail("a file as secrets_dir must be refused")
    Err(error) =>
      assert_eq(
        error,
        "refusing to use the console secret directory " +
        secret_store_debug_quote(file_as_dir) +
        ": it exists but is not a directory",
      )
  }
  assert_eq(read_fixture(file_as_dir), b"x")
}
