// Black-box tests for the spend quota reader (ported from quota.rs): only lines carrying the
// optional owner field count, negative costs are clamped, malformed lines are skipped, and a
// missing ledger reads as zero while an unreadable one is an error.

///|
let quota_ledger : String = "{\"ts\":1,\"model\":\"m\",\"cost_usd\":0.25,\"owner\":\"alice\"}\n{\"ts\":2,\"model\":\"m\",\"cost_usd\":9.0}\n{\"ts\":3,\"model\":\"m\",\"cost_usd\":0.5,\"owner\":\"alice\"}\n{\"ts\":4,\"model\":\"m\",\"cost_usd\":null,\"owner\":\"alice\"}\n{\"ts\":5,\"model\":\"m\",\"cost_usd\":2.0,\"owner\":\"bob\"}\n{\"ts\":6,\"model\":\"m\"\n{\"ts\":7,\"model\":\"m\",\"cost_usd\":-5.0,\"owner\":\"alice\"}\n"

///|
test "quota: spend counts only the owner's attributed lines" {
  let alice = @core.sum_spend_text(quota_ledger, "alice")
  assert_eq(alice, 0.75)
  assert_eq(@core.sum_spend_text(quota_ledger, "bob"), 2.0)
  assert_eq(@core.sum_spend_text(quota_ledger, "carol"), 0.0)
}

///|
test "quota: sum_spend takes already-read lines directly" {
  let lines = [
    "{\"cost_usd\":1.5,\"owner\":\"alice\"}", "{\"cost_usd\":0.5,\"owner\":\"alice\"}",
  ]
  assert_eq(@core.sum_spend(lines.iter(), "alice"), 2.0)
  // A non-object JSON value, a string cost and a missing owner are all skipped.
  let odd = [
    "[]", "{\"cost_usd\":\"1.5\",\"owner\":\"alice\"}", "{\"cost_usd\":1.5,\"owner\":7}",
    "{\"cost_usd\":1.5,\"owner\":\"bob\"}",
  ]
  assert_eq(@core.sum_spend(odd.iter(), "alice"), 0.0)
}

///|
test "quota: a missing ledger is zero spend and an unreadable one is an error" {
  let root = temp_dir("quota")
  defer cleanup(root)

  // A path that does not exist yet.
  let missing = root + "/nowhere/usage.jsonl"
  match @core.spend_usd_for_owner(missing, "alice") {
    Ok(spend) => assert_eq(spend, 0.0)
    Err(error) => fail("a missing ledger must be zero spend, got: " + error)
  }

  // A ledger on disk is summed.
  let path = root + "/usage.jsonl"
  @fs.write_string_to_file(path, quota_ledger) catch {
    _ => fail("could not write the ledger")
  }
  match @core.spend_usd_for_owner(path, "alice") {
    Ok(spend) => assert_eq(spend, 0.75)
    Err(error) => fail("could not read the ledger: " + error)
  }

  // A directory where the file should be is an I/O error, not "no spend".
  let directory = root + "/directory-ledger"
  match @core.create_dir_all(directory) {
    Ok(_) => ()
    Err(error) => fail("could not create the directory: " + error)
  }
  match @core.spend_usd_for_owner(directory, "alice") {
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
  match @core.spend_usd_for_owner(invalid, "alice") {
    Err(error) => assert_eq(error, "stream did not contain valid UTF-8")
    Ok(_) => fail("an invalid UTF-8 ledger must be an error")
  }
}

///|
#cfg(all(target="native", not(platform="windows")))
test "quota: a directory ledger reports Is a directory (os error 21), like Rust" {
  let root = temp_dir("quota-dir-text")
  defer cleanup(root)
  let directory = root + "/usage.jsonl"
  match @core.create_dir_all(directory) {
    Ok(_) => ()
    Err(error) => fail("could not create the directory: " + error)
  }
  // Rust's fs::read_to_string on a directory fails with EISDIR; the API wraps this as
  // "could not read the usage ledger <path> to check the spend quota: <this>".
  match @core.spend_usd_for_owner(directory, "alice") {
    Err(error) => assert_eq(error, "Is a directory (os error 21)")
    Ok(_) => fail("a directory ledger must be an error")
  }
}
