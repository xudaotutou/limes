///|
/// Provider-key source selection: pure, no filesystem. The key value is compared here but
/// never printed by the implementation or the setup summary.

///|
fn key_of(result : Result[SelectedKey, String]) -> SelectedKey raise {
  match result {
    Ok(selected) => selected
    Err(error) => {
      fail("expected a selected key, got: \{error}")
      SelectedKey::{ key: "", source: KeySource::Existing, }
    }
  }
}

///|
test "key: --key-file beats LIMES_API_KEY, which beats an existing key only with force" {
  // No existing key: --key-file first, then LIMES_API_KEY.
  let from_file = key_of(
    choose_provider_key(None, Some("sk-file\n"), Some("sk-env"), false),
  )
  @debug.assert_eq(from_file.key, "sk-file")
  @debug.assert_eq(from_file.source, KeySource::KeyFile)
  let from_env = key_of(
    choose_provider_key(None, None, Some("sk-env\n"), false),
  )
  @debug.assert_eq(from_env.key, "sk-env")
  @debug.assert_eq(from_env.source, KeySource::Env)

  // An existing non-empty provider.key is kept unless --force is set, even when new
  // sources were supplied.
  let kept = key_of(
    choose_provider_key(
      Some("sk-old\n"),
      Some("sk-file"),
      Some("sk-env"),
      false,
    ),
  )
  @debug.assert_eq(kept.key, "sk-old")
  @debug.assert_eq(kept.source, KeySource::Existing)
  let kept_env_only = key_of(
    choose_provider_key(Some("sk-old"), None, Some("sk-env"), false),
  )
  @debug.assert_eq(kept_env_only.key, "sk-old")
  @debug.assert_eq(kept_env_only.source, KeySource::Existing)

  // --force allows replacement from a source, --key-file still beating the environment.
  let forced_file = key_of(
    choose_provider_key(Some("sk-old"), Some("sk-file"), Some("sk-env"), true),
  )
  @debug.assert_eq(forced_file.key, "sk-file")
  @debug.assert_eq(forced_file.source, KeySource::KeyFile)
  let forced_env = key_of(
    choose_provider_key(Some("sk-old"), None, Some("sk-env"), true),
  )
  @debug.assert_eq(forced_env.key, "sk-env")
  @debug.assert_eq(forced_env.source, KeySource::Env)
  // --force with no new source keeps the existing key rather than emptying it.
  let forced_keep = key_of(
    choose_provider_key(Some("sk-old"), None, None, true),
  )
  @debug.assert_eq(forced_keep.key, "sk-old")
  @debug.assert_eq(forced_keep.source, KeySource::Existing)
}

///|
test "key: blank values count as absent and missing sources are a clear error" {
  // An empty/blank existing key is not "existing".
  let blank_existing = key_of(
    choose_provider_key(Some("  \n"), Some("sk-file"), Some("sk-env"), false),
  )
  @debug.assert_eq(blank_existing.key, "sk-file")
  @debug.assert_eq(blank_existing.source, KeySource::KeyFile)
  // A blank environment value falls through to the existing key.
  let blank_env = key_of(
    choose_provider_key(Some("sk-old"), None, Some("  \n"), true),
  )
  @debug.assert_eq(blank_env.key, "sk-old")
  @debug.assert_eq(blank_env.source, KeySource::Existing)
  // Blank key-file content (the caller normally rejects this) falls through to LIMES_API_KEY.
  let blank_file = key_of(
    choose_provider_key(None, Some(" \n"), Some("sk-env"), false),
  )
  @debug.assert_eq(blank_file.key, "sk-env")
  @debug.assert_eq(blank_file.source, KeySource::Env)
  // Keys are trimmed of surrounding whitespace/newlines before storage.
  let trimmed = key_of(
    choose_provider_key(None, Some("  sk-file  \n"), None, false),
  )
  @debug.assert_eq(trimmed.key, "sk-file")
  // Nothing at all: an error that says how to supply a key and never prints one.
  match choose_provider_key(None, None, None, false) {
    Ok(_) => fail("no key source must fail")
    Err(error) => {
      check(error.contains("set LIMES_API_KEY or pass --key-file"), error)
      check(error.contains("never printed"), error)
      check(error.contains("config.json"), error)
    }
  }
}

///|
test "key: source labels" {
  @debug.assert_eq(KeySource::KeyFile.as_str(), "--key-file")
  @debug.assert_eq(KeySource::Env.as_str(), "LIMES_API_KEY")
  @debug.assert_eq(KeySource::Existing.as_str(), "existing provider.key")
}
