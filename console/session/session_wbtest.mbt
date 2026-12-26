// Whitebox tests for console/session: private parsing/path helpers, the flock-based
// liveness check, the symlink fallback, and the live SIGUSR1 stop against a dummy host.
// Public-API behaviour is covered by session_test.mbt, mirroring crates/session/tests/session.rs.
// C hooks below are test-only (native.c); each test uses its own fixture root.

///|
#cfg(not(platform="windows"))
#borrow(target, link)
extern "C" fn test_symlink_ffi(target : Bytes, link : Bytes) -> Int32 = "limes_session_test_symlink"

///|
#cfg(not(platform="windows"))
#borrow(path)
extern "C" fn test_hold_lock_ffi(path : Bytes) -> Int32 = "limes_session_test_hold_lock"

///|
#cfg(not(platform="windows"))
extern "C" fn test_release_lock_ffi(fd : Int32) -> Unit = "limes_session_test_release_lock"

///|
#cfg(not(platform="windows"))
extern "C" fn test_spawn_dummy_host_ffi() -> Int32 = "limes_session_test_spawn_dummy_host"

///|
#cfg(not(platform="windows"))
extern "C" fn test_spawn_plain_sleep_ffi() -> Int32 = "limes_session_test_spawn_plain_sleep"

///|
#cfg(not(platform="windows"))
extern "C" fn test_wait_ready_ffi(pid : Int32) -> Int32 = "limes_session_test_wait_ready"

///|
#cfg(not(platform="windows"))
extern "C" fn test_wait_for_signal_ffi(pid : Int32) -> Int32 = "limes_session_test_wait_for_signal"

///|
#cfg(not(platform="windows"))
extern "C" fn test_is_alive_ffi(pid : Int32) -> Int32 = "limes_session_test_is_alive"

///|
#cfg(not(platform="windows"))
extern "C" fn test_kill_and_reap_ffi(pid : Int32) -> Unit = "limes_session_test_kill_and_reap"

///|
#cfg(not(platform="windows"))
extern "C" fn test_sleep_ms_ffi(ms : Int32) -> Unit = "limes_session_test_sleep_ms"

///|
#cfg(not(platform="windows"))
fn wb_temp_root(tag : String) -> String {
  let base = match @env.get_env_var("TMPDIR") {
    Some(tmp) => if tmp == "" { "/tmp" } else { tmp }
    None => "/tmp"
  }
  let root = join_path(base, "limes-session-mbt-wb-" + tag)
  remove_tree(root)
  ignore(mkdir_p(root))
  root
}

///|
#cfg(not(platform="windows"))
fn remove_tree(path : String) -> Unit {
  let names = match list_dir_names(path) {
    Some(names) => names
    None => return
  }
  for name in names {
    let child = join_path(path, name)
    if path_is_dir(child) {
      remove_tree(child)
    } else {
      @fs.remove_file(child) catch {
        _ => ()
      }
    }
  }
  @fs.remove_dir(path) catch {
    _ => ()
  }
}

///|
#cfg(not(platform="windows"))
fn wb_write(path : String, text : String) -> Unit raise {
  ignore(mkdir_p(parent_path(path)))
  @fs.write_string_to_file(path, text) catch {
    error => fail("could not write fixture \{path}: \{@debug.to_string(error)}")
  }
}

///|
#cfg(not(platform="windows"))
fn wb_open(dir : String) -> Session raise {
  match Session::open(dir) {
    Ok(session) => session
    Err(message) => fail("could not open session \{dir}: \{message}")
  }
}

///|
#cfg(not(platform="windows"))
fn wb_session_dir(root : String, id : String) -> String {
  let dir = join_path(join_path(root, "sessions"), id)
  ignore(mkdir_p(dir))
  dir
}

///|
test "wbtest: parse_i32_decimal_detailed follows Rust str::parse::<i32>" {
  assert_eq(parse_i32_decimal_detailed("0"), Ok(0))
  assert_eq(parse_i32_decimal_detailed("7"), Ok(7))
  assert_eq(parse_i32_decimal_detailed("007"), Ok(7))
  assert_eq(parse_i32_decimal_detailed("+5"), Ok(5))
  assert_eq(parse_i32_decimal_detailed("-1"), Ok(-1))
  assert_eq(parse_i32_decimal_detailed("-0"), Ok(0))
  assert_eq(parse_i32_decimal_detailed("2147483647"), Ok(2147483647))
  assert_eq(parse_i32_decimal_detailed("-2147483648"), Ok(-2147483647 - 1))
  // The failure text is Rust's ParseIntError Display, in its overflow-first order.
  assert_eq(
    parse_i32_decimal_detailed("2147483648"),
    Err("number too large to fit in target type"),
  )
  assert_eq(
    parse_i32_decimal_detailed("-2147483649"),
    Err("number too small to fit in target type"),
  )
  assert_eq(
    parse_i32_decimal_detailed("99999999999999999999x"),
    Err("number too large to fit in target type"),
  )
  assert_eq(
    parse_i32_decimal_detailed("-99999999999999999999x"),
    Err("number too small to fit in target type"),
  )
  assert_eq(
    parse_i32_decimal_detailed(""),
    Err("cannot parse integer from empty string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("+"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("-"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("12x"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("0x10"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("5.0"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed(" 5"),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("5 "),
    Err("invalid digit found in string"),
  )
  assert_eq(
    parse_i32_decimal_detailed("1_000"),
    Err("invalid digit found in string"),
  )
}

///|
test "wbtest: rust_debug_string matches Rust Debug for str" {
  assert_eq(rust_debug_string("plain"), "\"plain\"")
  assert_eq(rust_debug_string("a\"b"), "\"a\\\"b\"")
  assert_eq(rust_debug_string("a\\b"), "\"a\\\\b\"")
  assert_eq(rust_debug_string("a'b"), "\"a'b\"")
  assert_eq(rust_debug_string("a\tb"), "\"a\\tb\"")
  assert_eq(rust_debug_string("a\nb"), "\"a\\nb\"")
  assert_eq(rust_debug_string("a\rb"), "\"a\\rb\"")
  assert_eq(rust_debug_string("a\u{0}b"), "\"a\\0b\"")
  assert_eq(rust_debug_string("a\u{1}b"), "\"a\\u{1}b\"")
  assert_eq(rust_debug_string("a\u{7f}b"), "\"a\\u{7f}b\"")
}

///|
test "wbtest: decimal u64/i64 parsers are exact and overflow-safe" {
  assert_eq(parse_u64_decimal("0"), Some(0UL))
  assert_eq(parse_u64_decimal("42"), Some(42UL))
  assert_eq(parse_u64_decimal("9007199254740993"), Some(9007199254740993UL))
  assert_eq(
    parse_u64_decimal("18446744073709551615"),
    Some(18446744073709551615UL),
  )
  assert_eq(parse_u64_decimal("18446744073709551616"), None)
  assert_eq(parse_u64_decimal("99999999999999999999999"), None)
  assert_eq(parse_u64_decimal("-1"), None)
  assert_eq(parse_u64_decimal(""), None)
  assert_eq(parse_u64_decimal("1.0"), None)
  assert_eq(parse_u64_decimal("+1"), None)
  assert_eq(parse_i64_decimal("0"), Some(0L))
  assert_eq(parse_i64_decimal("-1"), Some(-1L))
  assert_eq(
    parse_i64_decimal("9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_eq(
    parse_i64_decimal("-9223372036854775808"),
    Some(-9223372036854775807L - 1L),
  )
  assert_eq(parse_i64_decimal("9223372036854775808"), None)
  assert_eq(parse_i64_decimal("-9223372036854775809"), None)
  assert_eq(parse_i64_decimal("1e2"), None)
  assert_eq(parse_i64_decimal("-"), None)
}

///|
test "wbtest: JSON integer checks match serde_json as_u64/as_i64" {
  let parsed = @json.parse(
    "{\"a\":1,\"b\":1.0,\"c\":1e2,\"d\":-3,\"e\":18446744073709551615,\"f\":18446744073709551616,\"g\":9007199254740993,\"h\":9223372036854775808,\"i\":null,\"j\":\"5\"}",
    preserve_number_repr=true,
  ) catch {
    _ => fail("fixture JSON did not parse")
  }
  assert_eq(json_u64(json_field(parsed, "a")), Some(1UL))
  assert_eq(json_u64(json_field(parsed, "b")), None)
  assert_eq(json_u64(json_field(parsed, "c")), None)
  assert_eq(json_u64(json_field(parsed, "d")), None)
  assert_eq(json_u64(json_field(parsed, "e")), Some(18446744073709551615UL))
  assert_eq(json_u64(json_field(parsed, "f")), None)
  assert_eq(json_u64(json_field(parsed, "g")), Some(9007199254740993UL))
  assert_eq(json_u64(json_field(parsed, "i")), None)
  assert_eq(json_u64(json_field(parsed, "j")), None)
  assert_eq(json_i64(json_field(parsed, "a")), Some(1L))
  assert_eq(json_i64(json_field(parsed, "b")), None)
  assert_eq(json_i64(json_field(parsed, "c")), None)
  assert_eq(json_i64(json_field(parsed, "d")), Some(-3L))
  assert_eq(json_i64(json_field(parsed, "h")), None)
  assert_eq(json_i64(json_field(parsed, "i")), None)
  assert_eq(json_f64(json_field(parsed, "a")), Some(1.0))
  assert_eq(json_f64(json_field(parsed, "b")), Some(1.0))
  assert_eq(json_f64(json_field(parsed, "i")), None)
  assert_eq(json_bool_field(parsed, "a"), None)
  // Non-object values behave like serde's indexing: every field is absent.
  assert_eq(json_string_field(parsed, "a"), None)
  let list = @json.parse("[1,2]") catch { _ => fail("parse") }
  assert_eq(json_u64(json_field(list, "id")), None)
  assert_eq(json_string_field(list, "event"), None)
  assert_eq(json_bool_field(list, "stopped_early"), None)
}

///|
test "wbtest: path helpers follow Rust Path semantics" {
  assert_eq(join_path("/a/b", "c"), "/a/b/c")
  assert_eq(join_path("/a/b/", "c"), "/a/b/c")
  assert_eq(join_path("/a", ""), "/a")
  assert_eq(join_path("", "name"), "name")
  assert_eq(path_basename("/a/b/c"), "c")
  assert_eq(path_basename("/a/b/"), "b")
  assert_eq(path_basename("/"), "")
  assert_eq(path_basename("."), "")
  assert_eq(path_basename(".."), "")
  assert_eq(path_basename("a"), "a")
  assert_eq(parent_path("/a/b/c"), "/a/b")
  assert_eq(parent_path("/a"), "/")
  assert_eq(parent_path("a"), "")
  assert_eq(parent_path("/a/b/"), "/a")
  assert_eq(path_is_absolute("/x"), true)
  assert_eq(path_is_absolute("./x"), false)
  assert_eq(path_is_absolute("x"), false)
}

///|
test "wbtest: trimming uses Rust's Unicode White_Space set" {
  assert_eq(
    trim_ws(" \t\n\r\u{000B}\u{000C}\u{0085}\u{00A0}x\u{2003}\u{3000} "),
    "x",
  )
  assert_eq(trim_ws("\u{00A0}\u{2028}"), "")
  assert_eq(trim_ws("  hello  "), "hello")
  assert_eq(trim_ws("a  b"), "a  b")
  assert_eq(trim_start_ws("\u{00A0} [human] hi").to_owned(), "[human] hi")
}

///|
#cfg(not(platform="windows"))
test "wbtest: is_running is true only while another descriptor holds the lock" {
  let root = wb_temp_root("lock")
  let dir = wb_session_dir(root, "demo")
  assert_eq(is_running(dir), false, msg="no .lock means idle")
  let lock = join_path(dir, ".lock")
  wb_write(lock, "")
  assert_eq(is_running(dir), false, msg="an unlocked .lock means idle")
  let fd = test_hold_lock_ffi(@utf8.encode(lock))
  if fd < 0 {
    fail("could not hold flock: " + fd.to_string())
  }
  assert_eq(is_running(dir), true, msg="a held lock means running")
  let session = wb_open(dir)
  assert_eq(session.is_running(), true)
  test_release_lock_ffi(fd)
  assert_eq(
    is_running(dir),
    false,
    msg="releasing the lock makes it idle again",
  )
  assert_eq(session.is_running(), false)
  remove_tree(root)
}

///|
#cfg(not(platform="windows"))
test "wbtest: a transcript that is a symlink is read through" {
  let root = wb_temp_root("symlink")
  let dir = wb_session_dir(root, "demo")
  let transcript = "[{\"role\":\"system\",\"content\":\"you are an agent\"}]"
  wb_write(join_path(join_path(dir, "memory"), "transcript.json"), transcript)
  let legacy = join_path(dir, "transcript.json")
  let rc = test_symlink_ffi(
    @utf8.encode("memory/transcript.json"),
    @utf8.encode(legacy),
  )
  if rc != 0 {
    fail("could not create symlink: " + rc.to_string())
  }
  assert_eq(path_is_file(legacy), true)
  assert_eq(read_text_strict(legacy), Some(transcript))
  let session = wb_open(dir)
  assert_eq(
    session.transcript_path(),
    join_path(join_path(dir, "memory"), "transcript.json"),
  )
  let events = session.timeline(None)
  assert_eq(events.length(), 1)
  assert_eq(events[0].detail, "you are an agent")
  remove_tree(root)
}

///|
#cfg(not(platform="windows"))
test "wbtest: request_stop signals a live limes process and reaps it" {
  let root = wb_temp_root("stop-live")
  let dir = wb_session_dir(root, "demo")
  let session = wb_open(dir)
  let pid = test_spawn_dummy_host_ffi()
  if pid <= 0 {
    fail("could not spawn the dummy host: " + pid.to_string())
  }
  if test_wait_ready_ffi(pid) != 1 {
    test_kill_and_reap_ffi(pid)
    fail("the dummy host never appeared as a limes process")
  }
  // Leading/trailing whitespace and a leading '+' are accepted, as Rust's trim + parse.
  wb_write(join_path(dir, "host.pid"), "  +" + pid.to_string() + " \r\n")
  match session.request_stop() {
    Err(message) => {
      test_kill_and_reap_ffi(pid)
      fail("request_stop failed for a live limes host: " + message)
    }
    Ok(_) => ()
  }
  let signal = test_wait_for_signal_ffi(pid)
  if signal != 1 {
    fail(
      "expected the dummy host to die from SIGUSR1, wait status " +
      signal.to_string(),
    )
  }
  assert_eq(path_is_file(join_path(dir, "stop")), false)
  remove_tree(root)
}

///|
#cfg(not(platform="windows"))
test "wbtest: request_stop refuses a live pid that is not a limes process" {
  let root = wb_temp_root("stop-plain")
  let dir = wb_session_dir(root, "demo")
  let session = wb_open(dir)
  let pid = test_spawn_plain_sleep_ffi()
  if pid <= 0 {
    fail("could not spawn the plain sleep: " + pid.to_string())
  }
  test_sleep_ms_ffi(150)
  wb_write(join_path(dir, "host.pid"), pid.to_string() + "\n")
  let message = match session.request_stop() {
    Ok(_) => {
      test_kill_and_reap_ffi(pid)
      fail("request_stop signalled a live non-limes process")
    }
    Err(message) => message
  }
  if !message.contains("stale") {
    test_kill_and_reap_ffi(pid)
    fail("expected a stale-pid refusal, got: " + message)
  }
  if test_is_alive_ffi(pid) != 1 {
    fail("the non-limes process must still be alive after the refusal")
  }
  test_kill_and_reap_ffi(pid)
  remove_tree(root)
}
