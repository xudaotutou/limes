///|
/// Start-path pure pieces: token format and freshness. The container bootstrap itself
/// (argv/env/mounts/ownership/health/down) is covered in `bootstrap_wbtest.mbt`.

///|
test "start: hex encoding is lower case, two chars per byte, leading zeros kept" {
  @debug.assert_eq(hex_lowercase_bytes(b""), "")
  @debug.assert_eq(hex_lowercase_bytes(b"\x00"), "00")
  @debug.assert_eq(hex_lowercase_bytes(b"\x0f\xa5\xff"), "0fa5ff")
  @debug.assert_eq(
    hex_lowercase_bytes(b"\x00\x01\x09\x0a\x0f\x10\x7f\x80\xfe\xff"),
    "0001090a0f107f80feff",
  )
}

///|
test "start: generated token is 64 lower-case hex chars and fresh per call" {
  let first = match generate_console_token() {
    Ok(token) => token
    Err(error) => {
      fail("token generation failed: \{error}")
      ""
    }
  }
  @debug.assert_eq(first.length(), 64)
  for char in first {
    let ok = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f')
    check(ok, "token character \{char} must be lower-case hex")
  }
  let second = match generate_console_token() {
    Ok(token) => token
    Err(_) => ""
  }
  @debug.assert_eq(second.length(), 64)
  check(first != second, "two generated tokens must differ")
}
