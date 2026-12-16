// Black-box tests for session id validation: the traversal and reserved-name rules ported
// from the Rust ids.rs tests.

///|
fn invalid_id(id : String) -> String raise {
  match @core.validate_session_id(id) {
    Ok(_) => fail("expected " + id + " to be refused")
    Err(error) => error.message()
  }
}

///|
test "ids: ordinary ids are accepted" {
  for
    id in [
      "demo", "s1765400000-1234", "probe", "a_b-c.d", "session with spaces", "ümlaut",
    ] {
    assert_eq(@core.validate_session_id(id) is Ok(_), true)
  }
}

///|
test "ids: escaping and reserved ids are refused" {
  let long = "x".repeat(@core.MAX_ID_LEN + 1)
  for
    id in [
      "", " ", "\t", "..", "../../etc", "..%2f..%2fetc", "/etc", "a/b", "a\\b", ".hidden",
      "..\\..\\windows", "a\u{0}b", "line\nbreak", long,
    ] {
    match @core.validate_session_id(id) {
      Ok(_) => fail("expected " + id + " to be refused")
      Err(_) => ()
    }
  }
}

///|
test "ids: the reason is readable" {
  // A bare parent link is refused for the traversal rule itself.
  assert_eq(invalid_id("..").contains(".."), true)
  // A separator is caught first, and the message says so.
  assert_eq(invalid_id("../etc").contains("separator"), true)
  // The byte bound is 128 bytes, not 128 UTF-16 code units.
  let multi_byte = "ü".repeat(64)
  assert_eq(@core.utf8_len(multi_byte), 128)
  assert_eq(@core.validate_session_id(multi_byte) is Ok(_), true)
  assert_eq(@core.validate_session_id(multi_byte + "a") is Ok(_), false)
}

///|
test "ids: a blank id says blank, an over-long id names the limit" {
  assert_eq(invalid_id("   "), "a session id must not be blank")
  assert_eq(
    invalid_id("x".repeat(@core.MAX_ID_LEN + 1)),
    "a session id must be at most 128 bytes",
  )
}
