///|
/// Provider key selection for `setup`: which source wins, and the guarantee that the
/// key value is only ever handled as data (never printed, logged or written to
/// config.json).

///|
/// Where the provider key stored in provider.key came from.
#derive(Eq, Debug)
pub(all) enum KeySource {
  KeyFile
  Env
  Existing
}

///|
pub fn KeySource::as_str(self : KeySource) -> String {
  match self {
    KeyFile => "--key-file"
    Env => "LIMES_API_KEY"
    Existing => "existing provider.key"
  }
}

///|
#derive(Eq, Debug)
pub(all) struct SelectedKey {
  key : String
  source : KeySource
}

///|
fn trimmed_key(raw : String?) -> String? {
  match raw {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
}

///|
/// Pick the provider key for setup.
///
/// - A non-empty existing provider.key is kept unless `force` is set.
/// - With `force` (or no existing key), --key-file beats LIMES_API_KEY, which beats an
///   existing key. An explicitly passed --key-file is read and validated by the caller,
///   so an unreadable or empty file fails there; passing its content here as Some("")
///   still falls through to LIMES_API_KEY.
/// - With no source at all the error says how to supply one.
///
/// The returned key is trimmed of surrounding whitespace; it is never logged.
pub fn choose_provider_key(
  existing : String?,
  key_file_content : String?,
  env_key : String?,
  force : Bool,
) -> Result[SelectedKey, String] {
  let existing_clean = trimmed_key(existing)
  let file_clean = trimmed_key(key_file_content)
  let env_clean = trimmed_key(env_key)
  if !force {
    match existing_clean {
      Some(key) => return Ok(SelectedKey::{ key, source: Existing, })
      None => ()
    }
  }
  match file_clean {
    Some(key) => Ok(SelectedKey::{ key, source: KeyFile, })
    None =>
      match env_clean {
        Some(key) => Ok(SelectedKey::{ key, source: Env, })
        None =>
          match existing_clean {
            Some(key) => Ok(SelectedKey::{ key, source: Existing, })
            None =>
              Err(
                "no provider key found: set LIMES_API_KEY or pass --key-file FILE.\n\nThe provider key is stored in the config directory's provider.key (mode 0600) and handed only to each session's gateway sidecar; it is never printed, logged, put in argv or written into config.json.",
              )
          }
      }
  }
}
