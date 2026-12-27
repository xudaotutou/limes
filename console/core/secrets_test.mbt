///|
/// The core side of the secret-store read port: pure id validation, the `no-dir` and
/// `invalid-id` health short-circuits, predictable no-port behavior, and delegation to an
/// installed `SecretReadPort`. The file-backed read/health behavior lives in
/// `console/durable/secrets_wbtest.mbt`; the server installs that port at composition time.

///|
test "secret store: id validation, pure health short-circuits and no-port behavior" {
  let id = "sec_" + "0123456789abcdef01234567"
  assert_eq(@core.secret_id_is_valid("sec_short"), false)
  assert_eq(@core.secret_id_is_valid("sec_0123456789ABCDEF01234567"), false)
  assert_eq(@core.secret_id_is_valid(id), true)
  assert_eq(@core.secret_id_is_valid("sec_0123456789abcdef0123456g"), false)
  assert_eq(@core.secret_id_is_valid("sec_0123456789abcdef0123456"), false)
  assert_eq(@core.secret_id_is_valid("Sec_0123456789abcdef01234567"), false)
  assert_eq(@core.secret_id_is_valid(""), false)
  @core.clear_secret_read_port()
  defer @core.clear_secret_read_port()
  // Blank directory and invalid id are pure checks, independent of the port.
  assert_eq(@core.secret_health("", id), "no-dir")
  assert_eq(@core.secret_health("   ", id), "no-dir")
  assert_eq(@core.secret_health("/tmp", "../escape"), "invalid-id")
  // With no port installed, a valid non-empty request reports `unavailable` and the read
  // fails predictably instead of touching the filesystem.
  assert_eq(@core.secret_health("/tmp", id), "unavailable")
  match @core.secret_read_sync("/tmp", id) {
    Ok(_) => fail("read must fail without an installed secret read port")
    Err(error) =>
      assert_true(
        error.contains("secret read port is not installed"),
        msg=error,
      )
  }
}

///|
test "secret store port: health and read delegate to the installed port" {
  let dir = "/tmp/secrets"
  let id = "sec_0123456789abcdef01234567"
  let seen : Array[String] = []
  @core.install_secret_read_port(@core.SecretReadPort::{
    read: fn(secrets_dir, secret_id) {
      seen.push("read:" + secrets_dir + ":" + secret_id)
      Ok("value-sentinel")
    },
    health: fn(secrets_dir, secret_id) {
      seen.push("health:" + secrets_dir + ":" + secret_id)
      "missing"
    },
  })
  defer @core.clear_secret_read_port()
  // Invalid and blank inputs are pure and never reach the port.
  assert_eq(@core.secret_health("", id), "no-dir")
  assert_eq(@core.secret_health(dir, "../escape"), "invalid-id")
  assert_eq(seen.length(), 0)
  // Valid input delegates the health check.
  assert_eq(@core.secret_health(dir, id), "missing")
  assert_eq(seen.length(), 1)
  assert_eq(seen[0], "health:" + dir + ":" + id)
  // The synchronous read delegates unconditionally: the port owns the no-dir and invalid-id
  // error text, so even a blank directory reaches it.
  match @core.secret_read_sync(dir, id) {
    Ok(value) => assert_eq(value, "value-sentinel")
    Err(error) => fail("read through the port failed: " + error)
  }
  assert_eq(seen.length(), 2)
  assert_eq(seen[1], "read:" + dir + ":" + id)
  match @core.secret_read_sync("", id) {
    Ok(value) => assert_eq(value, "value-sentinel")
    Err(error) => fail("blank-dir read through the port failed: " + error)
  }
  assert_eq(seen.length(), 3)
  assert_eq(seen[2], "read::" + id)
}
