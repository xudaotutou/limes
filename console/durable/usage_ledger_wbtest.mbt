///|
/// Whitebox tests for the durable usage-ledger read, moved from `console/core/quota_test.mbt`
/// with the file-reading half of the spend quota: a missing ledger reads as empty text, a
/// ledger on disk is returned verbatim, an unreadable ledger is a Rust-style OS-error string
/// and invalid UTF-8 is refused with Rust's message.

///|
let usage_ledger_text : String = "{\"ts\":1,\"model\":\"m\",\"cost_usd\":0.25,\"owner\":\"alice\"}\n{\"ts\":2,\"model\":\"m\",\"cost_usd\":9.0}\n{\"ts\":3,\"model\":\"m\",\"cost_usd\":0.5,\"owner\":\"alice\"}\n{\"ts\":4,\"model\":\"m\",\"cost_usd\":null,\"owner\":\"alice\"}\n{\"ts\":5,\"model\":\"m\",\"cost_usd\":2.0,\"owner\":\"bob\"}\n{\"ts\":6,\"model\":\"m\"\n{\"ts\":7,\"model\":\"m\",\"cost_usd\":-5.0,\"owner\":\"alice\"}\n"

///|
#cfg(all(target="native", not(platform="windows")))
#borrow(target, path)
extern "C" fn usage_ledger_symlink(target : Bytes, path : Bytes) -> Int32 = "symlink"

///|
test "usage ledger: a missing ledger is empty and an unreadable one is an error" {
  let root = fixture_root("usage-ledger")
  defer cleanup_tree(root)

  // A path that does not exist yet reads as empty text.
  let missing = root + "/nowhere/usage.jsonl"
  match read_usage_ledger(missing) {
    Ok(text) => assert_eq(text, "")
    Err(error) => fail("a missing ledger must read as empty, got: " + error)
  }

  // A ledger on disk is returned verbatim for the core summation.
  let path = root + "/usage.jsonl"
  @fs.write_string_to_file(path, usage_ledger_text) catch {
    _ => fail("could not write the ledger")
  }
  match read_usage_ledger(path) {
    Ok(text) => assert_eq(text, usage_ledger_text)
    Err(error) => fail("could not read the ledger: " + error)
  }

  // A directory where the file should be is an I/O error, not "no spend".
  let directory = root + "/directory-ledger"
  ensure_dir(directory)
  match read_usage_ledger(directory) {
    Err(error) => {
      // The Rust io::Error display, not x/fs's "read <path>: file too large for Bytes".
      assert_eq(error.contains("file too large"), false)
      assert_eq(error.contains("(os error "), true)
    }
    Ok(_) => fail("a directory ledger must be an error")
  }

  // A ledger that is not valid UTF-8 is an error with Rust's message, not a lossy read.
  let invalid = root + "/invalid-utf8.jsonl"
  @fs.write_bytes_to_file(invalid, b"\xff\xfe") catch {
    _ => fail("could not write the invalid ledger")
  }
  match read_usage_ledger(invalid) {
    Err(error) => assert_eq(error, "stream did not contain valid UTF-8")
    Ok(_) => fail("an invalid UTF-8 ledger must be an error")
  }
}

///|
#cfg(all(target="native", not(platform="windows")))
test "usage ledger: a directory ledger reports Is a directory (os error 21), like Rust" {
  let root = fixture_root("usage-ledger-dir-text")
  defer cleanup_tree(root)
  let directory = root + "/usage.jsonl"
  ensure_dir(directory)
  // Rust's fs::read_to_string on a directory fails with EISDIR; the API wraps this as
  // "could not read the usage ledger <path> to check the spend quota: <this>".
  match read_usage_ledger(directory) {
    Err(error) => assert_eq(error, "Is a directory (os error 21)")
    Ok(_) => fail("a directory ledger must be an error")
  }
}

///|
#cfg(all(target="native", not(platform="windows")))
test "usage ledger: a broken symlink reads as a missing ledger" {
  let root = fixture_root("usage-ledger-broken-link")
  let link = root + "/usage.jsonl"
  // A broken symlink is invisible to cleanup_tree (path_exists follows it), so unlink it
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
  let target = root + "/nowhere.jsonl"
  let rc = usage_ledger_symlink(
    symlink_c_string(target),
    symlink_c_string(link),
  )
  assert_eq(rc, 0)
  // Rust's fs::read_to_string on a broken symlink is ErrorKind::NotFound, treated as zero
  // spend; path_exists follows the link and reports it as missing.
  match read_usage_ledger(link) {
    Ok(text) => assert_eq(text, "")
    Err(error) => fail("a broken symlink must read as empty, got: " + error)
  }
}
