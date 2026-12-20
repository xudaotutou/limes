///|
/// Token generation for the console host entry and the in-container `serve` path.
/// `start` mints a fresh console bearer token and a fresh internal MCP token per run;
/// neither is ever persisted, logged or put in argv or a URL.

///|
/// Lower-case hex, two characters per byte (leading zeros kept, never upper case).
pub fn hex_lowercase_bytes(bytes : Bytes) -> String {
  let buf = StringBuilder()
  for byte in bytes {
    buf.write_string(byte.to_hex())
  }
  buf.to_string()
}

///|
/// A fresh console token: 32 random bytes as 64 lower-case hex characters. It exists only
/// in this process's memory and the console container's environment; it is never
/// persisted, logged or put in a URL/argv. A platform random failure is fatal rather
/// than falling back to a weak source.
pub fn generate_console_token() -> Result[String, String] {
  match @env.rand(32) {
    Some(bytes) =>
      if bytes.length() == 32 {
        Ok(hex_lowercase_bytes(bytes))
      } else {
        Err(
          "could not read 32 random bytes for the console token (got \{bytes.length()}); refusing to start without a fresh token",
        )
      }
    None =>
      Err(
        "could not read 32 random bytes for the console token; refusing to start. The platform random source is unavailable.",
      )
  }
}
