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
/// A throwaway directory under the OS temp dir, unique per call and tag.
fn temp_dir(tag : String) -> String raise {
  let path = "/tmp/limes-core-" +
    tag +
    "-" +
    @env.now().to_string() +
    "-" +
    @env.now().to_string()
  let _ = @core.remove_entry(path)
  match @core.create_dir_all(path) {
    Ok(_) => ()
    Err(error) => fail("could not create temp dir: " + error)
  }
  path
}

///|
fn cleanup(path : String) -> Unit {
  match @core.remove_entry(path) {
    Ok(_) => ()
    Err(_) => ()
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
