///|
/// Whitebox tests for the retention sweep, moved from `console/core/retention_test.mbt` with
/// the module (it now lives in the durable layer, ADR 0037; the public API is unchanged):
/// only old ephemeral/ workspace copies are candidates, session records are never touched, a
/// symlink is unlinked rather than traversed, and days == 0 disables pruning.

///|
#cfg(all(target="native", not(platform="windows")))
#borrow(target, path)
extern "C" fn posix_symlink(target : Bytes, path : Bytes) -> Int32 = "symlink"

///|
/// Encode a path for the POSIX C `symlink(2)` call: `@utf8.encode` returns exact-length
/// bytes with no trailing NUL, which a C string parameter must not read past.
#cfg(all(target="native", not(platform="windows")))
fn symlink_c_string(text : String) -> Bytes {
  @utf8.encode(text + "\u{0}")
}

///|
fn retention_mtime_secs(path : String) -> UInt64 raise {
  let stamp = @fs.mtime(path) catch {
    @fs.IOError(message) => fail("could not stat " + path + ": " + message)
  }
  if stamp.sec() < 0 {
    0UL
  } else {
    stamp.sec().reinterpret_as_uint64()
  }
}

///|
async fn retention_wait_until(target : UInt64) -> Unit {
  while now_seconds() < target {
    @async.sleep(20)
  }
}

///|
fn retention_make_session(home : String, id : String) -> Unit {
  write_fixture(home, "sessions/" + id + "/meta.json", "{}")
  write_fixture(home, "sessions/" + id + "/transcript.json", "{}")
}

///|
/// A home with a session record, an old workspace copy, and a young copy created after the
/// old one by at least one whole second. Returns the old entry's newest mtime.
async fn retention_fixture(home : String) -> UInt64 {
  retention_make_session(home, "s1")
  retention_make_session(home, "old")
  write_fixture(home, "ephemeral/old/work/a.txt", "old")
  write_fixture(home, "ephemeral/.keep", "")
  let old_ts = retention_mtime_secs(home + "/ephemeral/old/work/a.txt")
  retention_wait_until(old_ts + 2UL)
  write_fixture(home, "ephemeral/young/work/a.txt", "young")
  old_ts
}

///|
test "retention: cutoff_for is strictly older than whole days and saturates" {
  assert_eq(EPHEMERAL_DIR, "ephemeral")
  assert_eq(DAY_SECONDS, 86_400UL)
  let now = 1_000_000UL
  assert_eq(cutoff_for(1UL, now), now - 86_400UL)
  assert_eq(cutoff_for(0UL, now), now)
  // Saturating, not wrapping, for an absurd threshold.
  assert_eq(cutoff_for(18446744073709551615UL, 0UL), 0UL)
  // A threshold beyond the epoch's age saturates at zero too.
  assert_eq(cutoff_for(1000UL, now), 0UL)
}

///|
async test "retention: candidates are old entries only and zero days means off" {
  let home = fixture_root("ret-candidates")
  defer cleanup_tree(home)
  let old_ts = retention_fixture(home)

  // With days = 1 the cutoff is old_ts + 1: the old entry (mtime old_ts) is eligible and
  // the young entry (created at least two seconds later) is not.
  let now = old_ts + 86_400UL + 1UL
  assert_eq(candidates(home, 0UL, now).length(), 0)

  let found = candidates(home, 1UL, now)
  assert_eq(found.length(), 1)
  assert_eq(found[0].session, "old")
  assert_eq(found[0].path, "ephemeral/old")
  assert_eq(found[0].bytes, 3UL)
  assert_eq(found[0].last_modified, old_ts)
  assert_eq(found[0].age_days, 1UL)

  // The young entry is not a candidate; hidden entries are never enumerated.
  let found = candidates(home, 1000UL, now)
  assert_eq(found.length(), 0)

  // A missing ephemeral/ is simply empty.
  let other = fixture_root("ret-missing")
  defer cleanup_tree(other)
  assert_eq(candidates(other, 30UL, now).length(), 0)
}

///|
async test "retention: prune removes the old copy and leaves session records and young copies" {
  let home = fixture_root("ret-prune")
  defer cleanup_tree(home)
  let old_ts = retention_fixture(home)
  let now = old_ts + 86_400UL + 1UL

  let report = prune(home, 1UL, now)
  assert_eq(report.days, 1UL)
  assert_eq(report.cutoff, old_ts + 1UL)
  assert_eq(report.removed.length(), 1)
  assert_eq(report.removed[0], "old")
  assert_eq(report.bytes_freed, 3UL)
  assert_eq(report.errors.length(), 0)

  assert_eq(@fs.path_exists(home + "/ephemeral/old"), false)
  assert_eq(@fs.path_exists(home + "/ephemeral/young"), true)
  assert_eq(@fs.path_exists(home + "/ephemeral/.keep"), true)
  // The session record is never in scope, even for a session named like the old copy.
  assert_eq(@fs.path_exists(home + "/sessions/old/meta.json"), true)
  assert_eq(@fs.path_exists(home + "/sessions/old/transcript.json"), true)
  assert_eq(@fs.path_exists(home + "/sessions/s1/meta.json"), true)

  // A second sweep finds nothing: pruning is idempotent.
  let report = prune(home, 1UL, now)
  assert_eq(report.removed.length(), 0)
  assert_eq(report.bytes_freed, 0UL)
}

///|
async test "retention: days == 0 disables prune and reports nothing removed" {
  let home = fixture_root("ret-off")
  defer cleanup_tree(home)
  let old_ts = retention_fixture(home)
  let now = old_ts + 86_400UL + 1UL

  let report = prune(home, 0UL, now)
  assert_eq(report.days, 0UL)
  assert_eq(report.cutoff, now)
  assert_eq(report.removed.length(), 0)
  assert_eq(report.errors.length(), 0)
  assert_eq(@fs.path_exists(home + "/ephemeral/old"), true)

  // A prune of a home with no ephemeral/ at all is a clean empty report.
  let empty = fixture_root("ret-empty")
  defer cleanup_tree(empty)
  let report = prune(empty, 30UL, now)
  assert_eq(report.removed.length(), 0)
  assert_eq(report.errors.length(), 0)
}

///|
#cfg(all(target="native", not(platform="windows")))
test "retention: a symlinked entry is never traversed" {
  let home = fixture_root("ret-symlink")
  defer cleanup_tree(home)
  retention_make_session(home, "s1")
  ensure_dir(home + "/ephemeral")
  let link = home + "/ephemeral/linked"
  let target = home + "/sessions"
  let rc = posix_symlink(symlink_c_string(target), symlink_c_string(link))
  assert_eq(rc, 0)

  // A freshly created link is young, so it is not a candidate; the walk never enters the
  // target, so sessions/s1 is not counted or removed.
  let found = candidates(home, 30UL, now_seconds())
  assert_eq(found.length(), 0)

  // Far in the future the link itself is old: it is a candidate with zero bytes and prune
  // unlinks the link, leaving the target untouched.
  let future = now_seconds() + 10UL * 365UL * 86_400UL
  let found = candidates(home, 30UL, future)
  assert_eq(found.length(), 1)
  assert_eq(found[0].session, "linked")
  assert_eq(found[0].bytes, 0UL)
  let report = prune(home, 30UL, future)
  assert_eq(report.removed.length(), 1)
  assert_eq(report.removed[0], "linked")
  assert_eq(report.errors.length(), 0)
  assert_eq(@fs.path_exists(link), false)
  assert_eq(@fs.path_exists(target + "/s1/meta.json"), true)
}

///|
test "retention: candidates sort by UTF-8 byte order, not shortlex" {
  // The names expose the difference between MoonBit's String::compare (shortlex: length
  // first, so the shorter "old-run" comes first) and Rust's String::cmp (UTF-8 bytes, so
  // 'e' < 'r' makes "old-empty" come first). The contract harness caught this against the
  // Rust oracle.
  assert_eq(utf8_byte_compare("old-empty", "old-run") < 0, true)
  assert_eq(utf8_byte_compare("old-run", "old-empty") > 0, true)
  assert_eq(utf8_byte_compare("old-run", "old-run"), 0)
  // Byte order is not length order: "aa" < "z" even though "z" is shorter.
  assert_eq(utf8_byte_compare("aa", "z") < 0, true)
  assert_eq(utf8_byte_compare("z", "aa") > 0, true)
  // A prefix sorts before the longer string.
  assert_eq(utf8_byte_compare("old", "old-run") < 0, true)
  assert_eq(utf8_byte_compare("old-run", "old-run-x") < 0, true)
  // Non-ASCII order is UTF-8 byte order: U+E000 is EE 80 80 and U+1F600 is F0 9F 98 80.
  assert_eq(utf8_byte_compare("\u{E000}", "😀") < 0, true)

  let home = fixture_root("ret-order")
  defer cleanup_tree(home)
  // Two old workspace copies in one second; no sleep needed because the clock is injected.
  write_fixture(home, "ephemeral/old-empty/work/a.txt", "x")
  write_fixture(home, "ephemeral/old-run/work/a.txt", "y")
  let t = retention_mtime_secs(home + "/ephemeral/old-empty/work/a.txt")
  let other = retention_mtime_secs(home + "/ephemeral/old-run/work/a.txt")
  let newest = if other > t { other } else { t }
  let now = newest + 86_400UL + 1UL

  let found = candidates(home, 1UL, now)
  assert_eq(found.length(), 2)
  assert_eq(found[0].session, "old-empty")
  assert_eq(found[1].session, "old-run")

  // prune removes in the same order, so PruneReport.removed and log_report agree with Rust.
  let report = prune(home, 1UL, now)
  assert_eq(report.removed.length(), 2)
  assert_eq(report.removed[0], "old-empty")
  assert_eq(report.removed[1], "old-run")
}
