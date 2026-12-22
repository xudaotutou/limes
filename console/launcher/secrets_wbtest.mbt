///|
/// Whitebox tests for the console secret store: exact bytes, private modes (0600 file,
/// 0700 directory), id validation against path traversal, atomic replacement, symlink
/// refusal and idempotent delete. No network or runtime needed.

///|
#cfg(not(platform="windows"))
fn secret_test_id_of(tag : String) -> String {
  let hex = "0123456789abcdef".to_array()
  let chars = tag.to_array()
  let buf = StringBuilder()
  buf.write_string("sec_")
  for i in 0..<24 {
    let c = if i < chars.length() { chars[i] } else { 'a' }
    let code = c.to_int()
    let digit = if code >= 48 && code <= 57 {
      code - 48
    } else if code >= 97 && code <= 102 {
      code - 87
    } else {
      i % 16
    }
    buf.write_char(hex[digit % 16])
  }
  buf.to_string()
}

///|
#cfg(not(platform="windows"))
async test "secrets: write, read, replace and delete use private modes and exact bytes" {
  let root = temp_root("limes-secrets")
  let dir = join_path(root, "config/secrets")
  let id = secret_test_id_of("a1")
  @debug.assert_eq(is_secret_id(id), true)
  @debug.assert_eq(id.length(), 28)
  // An existing directory is tightened to 0700, and the file is 0600.
  @fs.mkdir(dir, permission=0o755, recursive=true, allow_existing=true) catch {
    error => fail("mkdir: " + error.to_string())
  }
  @fs.chmod(dir, 0o755) catch {
    _ => ()
  }
  match secret_write(dir, id, "  value with spaces\nsecond line  ") {
    Ok(_) => ()
    Err(error) => fail("secret_write failed: " + error)
  }
  @debug.assert_eq(stat_mode(dir), Some("700"))
  let path = join_path(dir, id)
  @debug.assert_eq(stat_mode(path), Some("600"))
  match secret_read(dir, id) {
    Ok(value) => @debug.assert_eq(value, "  value with spaces\nsecond line  ")
    Err(error) => fail("secret_read failed: " + error)
  }
  // A replace overwrites the exact value (no temporary file left behind).
  match secret_write(dir, id, "rotated") {
    Ok(_) => ()
    Err(error) => fail("secret_write replace failed: " + error)
  }
  match secret_read(dir, id) {
    Ok(value) => @debug.assert_eq(value, "rotated")
    Err(error) => fail("secret_read after replace failed: " + error)
  }
  let entries = @fs.readdir(dir, sort=true)
  @debug.assert_eq(entries, [id])
  // Delete is idempotent: the first call removes it, the second is still Ok.
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("secret_delete failed: " + error)
  }
  @debug.assert_eq(@fs.exists(path), false)
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("second secret_delete must be idempotent: " + error)
  }
  // Reading a missing secret is a clear error naming the id, never a value.
  match secret_read(dir, id) {
    Ok(_) => fail("reading a deleted secret must fail")
    Err(error) => {
      check(error.contains(id), error)
      check(error.contains("not set"), error)
    }
  }
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "secrets: invalid ids are refused before any path is formed" {
  let root = temp_root("limes-secrets-ids")
  let dir = join_path(root, "config/secrets")
  let outside = join_path(root, "outside")
  @fs.write_text(outside, "do-not-touch") catch {
    error => fail("write outside: " + error.to_string())
  }
  let bad_ids : Array[String] = [
    "", "sec_", "sec_123", "sec_0123456789abcdef012345678", // 23 hex
     "sec_0123456789abcdef0123456789", // 25 hex
     "sec_0123456789ABCDEF01234567", // upper-case hex
     "sec_0123456789abcdef0123456g", // non-hex
     "../outside", "sec_0123456789abcdef01234567/..", "sec_/0123456789abcdef0123456",
    "sec_0123456789abcdef01234567\n",
  ]
  for bad in bad_ids {
    @debug.assert_eq(is_secret_id(bad), false)
    match secret_write(dir, bad, "x") {
      Ok(_) => fail("secret_write accepted invalid id " + debug_quote(bad))
      Err(error) => check(error.contains("invalid secret id"), error)
    }
    match secret_read(dir, bad) {
      Ok(_) => fail("secret_read accepted invalid id " + debug_quote(bad))
      Err(error) => check(error.contains("invalid secret id"), error)
    }
    match secret_delete(dir, bad) {
      Ok(_) => fail("secret_delete accepted invalid id " + debug_quote(bad))
      Err(error) => check(error.contains("invalid secret id"), error)
    }
  }
  // Nothing was created or removed outside the store.
  @debug.assert_eq(@fs.read_text(outside) catch { _ => "" }, "do-not-touch")
  let exists = @fs.exists(dir) catch { _ => false }
  @debug.assert_eq(exists, false)
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "secrets: symlinked directories and secret files are refused" {
  let root = temp_root("limes-secrets-links")
  let real_dir = join_path(root, "real-secrets")
  @fs.mkdir(real_dir, permission=0o700, recursive=true, allow_existing=true) catch {
    error => fail("mkdir: " + error.to_string())
  }
  let link_dir = join_path(root, "link-secrets")
  @fs.symlink(target=real_dir, link_dir) catch {
    error => fail("symlink dir: " + error.to_string())
  }
  let id = secret_test_id_of("b2")
  match secret_write(link_dir, id, "x") {
    Ok(_) => fail("a symlinked secret directory must be refused")
    Err(error) => check(error.contains("symlink"), error)
  }
  @debug.assert_eq(@fs.exists(join_path(real_dir, id)), false)

  // A symlink at the secret path is never read and never followed.
  let dir = join_path(root, "config/secrets")
  @fs.mkdir(dir, permission=0o700, recursive=true, allow_existing=true) catch {
    error => fail("mkdir: " + error.to_string())
  }
  let target = join_path(root, "target.txt")
  @fs.write_text(target, "target-secret") catch {
    error => fail("write target: " + error.to_string())
  }
  @fs.symlink(target~, join_path(dir, id)) catch {
    error => fail("symlink secret: " + error.to_string())
  }
  match secret_read(dir, id) {
    Ok(_) => fail("a symlinked secret must not be read")
    Err(error) => check(error.contains("symlink"), error)
  }
  // Delete unlinks the symlink itself and never the target.
  match secret_delete(dir, id) {
    Ok(_) => ()
    Err(error) => fail("secret_delete of a symlink failed: " + error)
  }
  @debug.assert_eq(@fs.exists(join_path(dir, id)), false)
  @debug.assert_eq(@fs.read_text(target) catch { _ => "" }, "target-secret")
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "secrets: an empty directory is refused and a non-directory is not replaced" {
  let root = temp_root("limes-secrets-dir")
  let id = secret_test_id_of("c3")
  match secret_write("", id, "x") {
    Ok(_) => fail("an empty secret directory must be refused")
    Err(error) => check(error.contains("secret directory is empty"), error)
  }
  let file_as_dir = join_path(root, "not-a-dir")
  @fs.write_text(file_as_dir, "x") catch {
    error => fail("write: " + error.to_string())
  }
  match secret_write(file_as_dir, id, "x") {
    Ok(_) => fail("a file as secrets_dir must be refused")
    Err(error) => check(error.contains("not a directory"), error)
  }
  @debug.assert_eq(@fs.read_text(file_as_dir) catch { _ => "" }, "x")
  cleanup(root)
}
