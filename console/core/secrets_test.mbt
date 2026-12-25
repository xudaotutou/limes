///|
/// The shared secret-store read side: id validation, file health and a synchronous read that
/// never exposes values or paths in its error sentences. The writer/launcher tests live in
/// `console/launcher/secrets_wbtest.mbt`; this pins the validation the leases and discovery
/// use.
test "secret store: health reports missing/symlink/non-regular and read validates the id" {
  let dir = "/tmp/limes-core-secrets-" + @env.now().to_string()
  @fs.create_dir(dir) catch {
    _ => ()
  }
  let id = "sec_" + "0123456789abcdef01234567"
  // Missing file: health `missing`, read fails without naming a value.
  assert_eq(@core.secret_health(dir, id), "missing")
  match @core.secret_read_sync(dir, id) {
    Ok(_) => fail("a missing secret must not read")
    Err(error) => assert_true(error.contains("is not set"))
  }
  // Invalid ids are refused before a path is formed, whatever exists on disk.
  assert_eq(@core.secret_id_is_valid("sec_short"), false)
  assert_eq(@core.secret_id_is_valid("sec_0123456789ABCDEF01234567"), false)
  assert_eq(@core.secret_id_is_valid(id), true)
  assert_eq(@core.secret_health(dir, "../escape"), "invalid-id")
  match @core.secret_read_sync(dir, "../escape") {
    Ok(_) => fail("an invalid id must not read")
    Err(error) => assert_true(error.contains("invalid secret id"))
  }
  // A directory with the id's name is not a regular file.
  @fs.create_dir(dir + "/" + id) catch {
    _ => ()
  }
  assert_eq(@core.secret_health(dir, id), "not-regular")
  @fs.remove_dir(dir + "/" + id) catch {
    _ => ()
  }
  // A regular file is `ok` and read returns its bytes verbatim.
  @fs.write_string_to_file(dir + "/" + id, "  value-with-spaces\n") catch {
    @fs.IOError(message) => fail("write: " + message)
  }
  assert_eq(@core.secret_health(dir, id), "ok")
  match @core.secret_read_sync(dir, id) {
    Ok(value) => assert_eq(value, "  value-with-spaces\n")
    Err(error) => fail("read: " + error)
  }
  // No secrets directory: health `no-dir`; read names the env var.
  assert_eq(@core.secret_health("", id), "no-dir")
  match @core.secret_read_sync("", id) {
    Ok(_) => fail("an empty secrets dir must not read")
    Err(error) => assert_true(error.contains("LIMES_CONSOLE_SECRETS_DIR"))
  }
  @fs.remove_dir(dir) catch {
    _ => ()
  }
}
