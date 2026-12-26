///|
/// Whitebox tests for the durable secret-store read side, moved from
/// `console/core/secrets_test.mbt` with the read/health implementation (ADR 0037 Phase 3):
/// id validation, missing/symlink/non-regular/no-dir health, verbatim reads, and error
/// sentences that never expose the value or a filesystem path.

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
