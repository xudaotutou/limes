// Shared helpers for the console/core black-box tests: an environment map for config
// parsing, a request-header lookup for auth tests, and throwaway home directories.
//
// These helpers mirror the Rust tests' Config::from_source() exactly.

///|
fn env_map(pairs : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in pairs {
    map[pair.0] = pair.1
  }
  map
}

///|
/// Parse a configuration from an explicit variable map (no process environment touched).
fn parse_config(
  pairs : Array[(String, String)],
  home : String?,
) -> Result[@core.Config, String] {
  let map = env_map(pairs)
  @core.Config::from_source(fn(name) { map.get(name) }, home)
}

///|
fn must_ok(
  pairs : Array[(String, String)],
  home : String?,
) -> @core.Config raise {
  match parse_config(pairs, home) {
    Ok(config) => config
    Err(error) => fail("expected a valid configuration, got: " + error)
  }
}

///|
fn must_fail(pairs : Array[(String, String)]) -> String raise {
  match parse_config(pairs, None) {
    Ok(_) => fail("expected the configuration to be refused")
    Err(error) => error
  }
}

///|
/// The file kind without following symlinks, or None when the path cannot be inspected.
/// Test-only local helper: production core is filesystem-free (ADR 0037 Phase 3).
fn test_lstat_kind(path : String) -> @fs.FileKind? {
  Some(@fs.kind(path, follow_symlink=false)) catch {
    _ => None
  }
}

///|
/// Create a directory and any missing parents (test-only local helper).
fn test_create_dir_all(path : String) -> Result[Unit, String] {
  if path.length() == 0 {
    return Ok(())
  }
  match test_lstat_kind(path) {
    Some(@fs.Directory) => return Ok(())
    _ => ()
  }
  let parent = @core.dirname(path)
  if parent.length() > 0 && parent != path {
    match test_create_dir_all(parent) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  @fs.create_dir(path) catch {
    @fs.IOError(message) => return Err(message)
  }
  Ok(())
}

///|
/// Remove a file, symlink or directory tree. A symlink is unlinked, never traversed
/// (test-only local helper).
fn test_remove_entry(path : String) -> Result[Unit, String] {
  match test_lstat_kind(path) {
    None => Ok(())
    Some(@fs.Directory) => {
      let names = @fs.read_dir(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      for name in names.to_owned() {
        let child = @core.join_path(path, name)
        match test_remove_entry(child) {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
      }
      @fs.remove_dir(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      Ok(())
    }
    Some(_) => {
      @fs.remove_file(path) catch {
        @fs.IOError(message) => return Err(message)
      }
      Ok(())
    }
  }
}

///|
/// A throwaway directory under the OS temp dir, unique per call and tag.
fn temp_dir(tag : String) -> String raise {
  let path = "/tmp/limes-core-" +
    tag +
    "-" +
    @env.now().to_string() +
    "-" +
    @env.now().to_string()
  let _ = test_remove_entry(path)
  match test_create_dir_all(path) {
    Ok(_) => ()
    Err(error) => fail("could not create temp dir: " + error)
  }
  path
}

///|
fn cleanup(path : String) -> Unit {
  match test_remove_entry(path) {
    Ok(_) => ()
    Err(_) => ()
  }
}

///|
/// A file-backed test `SecretReadPort` for the core lease tests. Core no longer touches the
/// filesystem for secrets; the real port is `console/durable/secrets.mbt` (installed by
/// `console/server`), so core tests install this small equivalent through the port.
fn install_test_secret_read_port() -> Unit {
  @core.install_secret_read_port(@core.SecretReadPort::{
    read: fn(secrets_dir, id) {
      if secrets_dir.trim().length() == 0 {
        return Err(
          "no console secrets directory is configured (set LIMES_CONSOLE_SECRETS_DIR)",
        )
      }
      let path = test_secret_path(secrets_dir, id)
      match test_lstat_kind(path) {
        Some(@fs.Regular) => ()
        Some(@fs.SymLink) =>
          return Err(
            "refusing to read the secret " +
            @core.debug_quote(id) +
            ": the value file is a symlink",
          )
        None =>
          return Err(
            "the secret " +
            @core.debug_quote(id) +
            " is not set (missing value file)",
          )
        _ =>
          return Err(
            "refusing to read the secret " +
            @core.debug_quote(id) +
            ": the value file is not a regular file",
          )
      }
      let value = @fs.read_file_to_string(path) catch {
        @fs.IOError(message) =>
          return Err(
            "could not read the secret " +
            @core.debug_quote(id) +
            ": " +
            message,
          )
      }
      Ok(value)
    },
    health: fn(secrets_dir, id) {
      if secrets_dir.trim().length() == 0 {
        return "no-dir"
      }
      let path = test_secret_path(secrets_dir, id)
      match test_lstat_kind(path) {
        Some(@fs.Regular) => "ok"
        Some(@fs.SymLink) => "symlink"
        None => "missing"
        _ => "not-regular"
      }
    },
  })
}

///|
fn test_secret_path(secrets_dir : String, id : String) -> String {
  if secrets_dir.has_suffix("/") {
    secrets_dir + id
  } else {
    secrets_dir + "/" + id
  }
}

///|
fn header_lookup(headers : Array[(String, String)]) -> (String) -> String? {
  let map : Map[String, String] = Map([])
  for pair in headers {
    map[pair.0] = pair.1
  }
  fn(name) {
    // Case-insensitive enough for the fixed names the tests use.
    match map.get(name) {
      Some(value) => Some(value)
      None => {
        let mut found : String? = None
        for pair in headers {
          if pair.0.equal_ignore_ascii_case(name) {
            found = Some(pair.1)
          }
        }
        found
      }
    }
  }
}

///|
fn bearer_header(token : String) -> (String) -> String? {
  header_lookup([("Authorization", "Bearer " + token)])
}
