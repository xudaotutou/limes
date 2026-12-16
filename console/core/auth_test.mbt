// Black-box tests for authentication: bearer parsing, constant-time comparison, the shared
// token identity, user-name validation and the request-level decision (public path,
// identity, 401) that the server calls. Ported from the Rust auth.rs cases.

///|
fn expect_identity(
  result : Result[@core.Identity, @core.Unauthorized],
) -> @core.Identity raise {
  match result {
    Ok(identity) => identity
    Err(failure) => fail("expected an identity, got 401: " + failure.message)
  }
}

///|
fn expect_unauthorized(
  result : Result[@core.Identity, @core.Unauthorized],
) -> @core.Unauthorized raise {
  match result {
    Ok(identity) => fail("expected a 401, got identity " + identity.user)
    Err(failure) => failure
  }
}

///|
test "auth: a well-formed bearer header yields the token" {
  assert_eq(@core.bearer_token(Some("Bearer s3cret")), Some("s3cret"))
  assert_eq(@core.bearer_token(Some("bearer s3cret")), Some("s3cret"))
  assert_eq(@core.bearer_token(Some("BEARER   s3cret")), Some("s3cret"))
  assert_eq(
    @core.bearer_token(Some("Bearer s3cret-1_2.3")),
    Some("s3cret-1_2.3"),
  )
  assert_eq(@core.bearer_token(Some("Bearer\ts3cret")), Some("s3cret"))
}

///|
test "auth: malformed and foreign bearer headers are refused" {
  assert_eq(@core.bearer_token(None), None)
  // A bare token is not a bearer header.
  assert_eq(@core.bearer_token(Some("s3cret")), None)
  assert_eq(@core.bearer_token(Some("Basic dXNlcjpwYXNz")), None)
  // The scheme alone is not enough.
  assert_eq(@core.bearer_token(Some("Bearer")), None)
  // Extra parts are malformed.
  assert_eq(@core.bearer_token(Some("Bearer a b")), None)
  assert_eq(@core.bearer_token(Some("   ")), None)
}

///|
test "auth: constant-time comparison is correct" {
  assert_eq(@core.constant_time_eq(b"same", b"same"), true)
  assert_eq(@core.constant_time_eq(b"", b""), true)
  assert_eq(@core.constant_time_eq(b"same", b"other"), false)
  assert_eq(@core.constant_time_eq(b"prefix", b"prefix-long"), false)
  assert_eq(@core.constant_time_eq(b"a", b"b"), false)
  assert_eq(@core.constant_time_eq_str("same", "same"), true)
  assert_eq(@core.constant_time_eq_str("same", "different"), false)
}

///|
test "auth: the shared token yields the configured operator" {
  let settings = @core.AuthSettings::token_mode_for("t0ken", "alice")
  let identity = expect_identity(
    @core.token_identity(settings, bearer_header("t0ken")),
  )
  assert_eq(identity.user, "alice")
  assert_eq(@core.Identity::new("alice").user, "alice")

  // token_mode keeps the default operator label.
  let default_settings = @core.AuthSettings::token_mode("t0ken")
  let identity = expect_identity(
    @core.token_identity(default_settings, bearer_header("t0ken")),
  )
  assert_eq(identity.user, @core.DEFAULT_TOKEN_USER)
  assert_eq(identity.user, "operator")

  let failure = expect_unauthorized(
    @core.token_identity(settings, bearer_header("wrong")),
  )
  assert_eq(failure.message, "missing or invalid bearer token")
  assert_eq(failure.challenge, true)
  let failure = expect_unauthorized(
    @core.token_identity(settings, header_lookup([])),
  )
  assert_eq(failure.message, "missing or invalid bearer token")
  assert_eq(failure.challenge, true)
}

///|
test "auth: removed header and JWT credentials do not authenticate" {
  let settings = @core.AuthSettings::token_mode_for("t0ken", "alice")
  // A proxy-style user header, with or without a proxy secret, is no longer a credential.
  for
    headers in [
      [("X-Forwarded-User", "alice")],
      [("X-Forwarded-User", "alice"), ("X-Proxy-Secret", "shared")],
      [("Authorization", "Bearer eyJhbGciOiJIUzI1NiJ9.e30.c2ln")],
      [("Authorization", "Basic dXNlcjpwYXNz")],
    ] {
    match
      @core.authenticate_request(
        settings,
        "/api/sessions",
        header_lookup(headers),
      ) {
      Err(failure) => {
        assert_eq(failure.message, "missing or invalid bearer token")
        assert_eq(failure.challenge, true)
      }
      _ => fail("only the shared bearer token may authenticate /api/sessions")
    }
  }
}

///|
test "auth: 401 constructors carry the challenge flag" {
  let bearer = @core.Unauthorized::bearer("missing or invalid bearer token")
  assert_eq(bearer.challenge, true)
  assert_eq(bearer.message, "missing or invalid bearer token")
  let plain = @core.Unauthorized::plain("plain failure")
  assert_eq(plain.challenge, false)
  assert_eq(plain.message, "plain failure")
}

///|
test "auth: user names are non-blank, bounded at 128 bytes and control-free" {
  assert_eq(@core.MAX_SUBJECT_BYTES, 128)

  match @core.validate_user_name("   ", "LIMES_CONSOLE_TOKEN_USER") {
    Ok(_) => fail("a blank user name must be refused")
    Err(message) => {
      assert_eq(message.contains("LIMES_CONSOLE_TOKEN_USER"), true)
      assert_eq(message.contains("must not be blank"), true)
    }
  }
  match @core.validate_user_name("bad\nuser", "LIMES_CONSOLE_TOKEN_USER") {
    Ok(_) => fail("a control character in a user name must be refused")
    Err(message) => {
      assert_eq(message.contains("LIMES_CONSOLE_TOKEN_USER"), true)
      assert_eq(message.contains("control characters"), true)
    }
  }
  match @core.validate_user_name("bad\ruser", "LIMES_CONSOLE_TOKEN_USER") {
    Ok(_) => fail("a carriage return in a user name must be refused")
    Err(message) => assert_eq(message.contains("control characters"), true)
  }
  // 64 two-byte characters are exactly 128 bytes; 65 are 130 and over the limit.
  match @core.validate_user_name("ü".repeat(64), "LIMES_CONSOLE_TOKEN_USER") {
    Ok(_) => ()
    Err(message) => fail("128 bytes must be accepted, got: " + message)
  }
  match @core.validate_user_name("ü".repeat(65), "LIMES_CONSOLE_TOKEN_USER") {
    Ok(_) => fail("a user name over 128 bytes must be refused")
    Err(message) => {
      assert_eq(message.contains("LIMES_CONSOLE_TOKEN_USER"), true)
      assert_eq(message.contains("at most 128 bytes"), true)
    }
  }
}

///|
test "auth: public paths bypass authentication; every other path is authenticated first" {
  let settings = @core.AuthSettings::token_mode_for("t0ken", "alice")

  // The health probe and the page shell are public: Ok(None).
  for path in ["/api/health", "/", "/index.html", "/assets/app.js", "/api"] {
    assert_eq(
      @core.authenticate_request(settings, path, header_lookup([])) is Ok(None),
      true,
    )
  }

  // Every /api path is authenticated, including paths that do not exist: 401 before 404.
  for
    path in [
      "/api/sessions", "/api/sessions/demo", "/api/nope", "/api/health/x",
    ] {
    assert_eq(
      @core.authenticate_request(settings, path, header_lookup([])) is Err(_),
      true,
    )
  }
  let ok = @core.authenticate_request(
    settings,
    "/api/sessions",
    bearer_header("t0ken"),
  )
  match ok {
    Ok(Some(identity)) => assert_eq(identity.user, "alice")
    _ => fail("expected the bearer token to authenticate /api/sessions")
  }

  // The path classification itself.
  assert_eq(@core.is_shell("/"), true)
  assert_eq(@core.is_shell("/api/sessions"), false)
  assert_eq(@core.is_shell("/api"), true)
  assert_eq(@core.is_public_path("/api/health"), true)
  assert_eq(@core.is_public_path("/api/healthz"), false)
  assert_eq(@core.is_public_path("/api/health/x"), false)
}
