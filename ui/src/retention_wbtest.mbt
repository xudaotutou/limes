///|
/// White-box tests for the retention raw parsers and display helpers in `retention.mbt`.
/// Pure: no DOM, no fetch; the view and the confirm/POST flow are covered by
/// `ui/test/wire.test.mjs`.

///|
test "retention: parser reads candidates/facts and rejects non-objects" {
  let body = "{" +
    "\"candidates\":[" +
    "{\"session\":\"probe\",\"path\":\"ephemeral/probe/work\",\"last_modified\":1797800000," +
    "\"age_days\":15,\"bytes\":2048}," +
    "{\"session\":\"bench\",\"path\":\"ephemeral/bench/work\",\"last_modified\":1797790000," +
    "\"age_days\":16,\"bytes\":512}," +
    "\"not an object\"]," +
    "\"cutoff\":1797810000,\"days\":14,\"enabled\":true,\"root\":\"/state/ephemeral\"}"
  let report = parse_retention(body).unwrap()
  assert_eq(report.candidates.length(), 2)
  let first = report.candidates[0]
  assert_eq(first.session, "probe")
  assert_eq(first.path, "ephemeral/probe/work")
  assert_eq(first.last_modified, 1797800000L)
  assert_eq(first.age_days, 15)
  assert_eq(first.bytes, 2048.0)
  assert_eq(report.candidates[1].age_days, 16)
  assert_eq(report.cutoff, 1797810000L)
  assert_eq(report.days, 14)
  assert_true(report.enabled)
  assert_eq(report.root, "/state/ephemeral")
  // Missing fields default rather than fabricating values; a non-object body is None.
  let missing = parse_retention("{\"candidates\":[]}").unwrap()
  assert_eq(missing.candidates.length(), 0)
  assert_eq(missing.days, 0)
  assert_false(missing.enabled)
  assert_eq(missing.root, "")
  assert_true(parse_retention("not json") is None)
  assert_true(parse_retention("[]") is None)
}

///|
test "retention: prune result parser reads removed/errors and rejects non-objects" {
  let body = "{" +
    "\"bytes_freed\":2560,\"cutoff\":1797810000,\"days\":14," +
    "\"errors\":[\"could not remove a: denied\", 7],\"removed\":[\"ephemeral/a\",\"ephemeral/b\"]}"
  let result = parse_retention_prune(body).unwrap()
  assert_eq(result.bytes_freed, 2560.0)
  assert_eq(result.cutoff, 1797810000L)
  assert_eq(result.days, 14)
  assert_eq(result.errors.join("|"), "could not remove a: denied")
  assert_eq(result.removed.join(","), "ephemeral/a,ephemeral/b")
  let empty = parse_retention_prune("{}").unwrap()
  assert_eq(empty.removed.length(), 0)
  assert_eq(empty.errors.length(), 0)
  assert_eq(empty.bytes_freed, 0.0)
  assert_true(parse_retention_prune("[]") is None)
  assert_true(parse_retention_prune("") is None)
}

///|
test "retention: summary/candidate/result text and notice decisions" {
  assert_eq(retention_days_text(14), "days: 14")
  assert_eq(retention_days_text(0), "days: 0")
  assert_eq(retention_enabled_text(true), "enabled: yes")
  assert_true(retention_enabled_text(false).contains("off"))
  assert_eq(retention_cutoff_text(0L), "cutoff: —")
  assert_true(retention_cutoff_text(1797810000L).has_prefix("cutoff: 20"))
  assert_eq(retention_root_text(""), "root: —")
  assert_eq(retention_root_text("/state/ephemeral"), "root: /state/ephemeral")
  assert_eq(retention_age_text(15), "age: 15 days")
  assert_eq(retention_bytes_text(2048.0), "bytes: 2.0 KB")
  assert_eq(retention_modified_text(0L), "modified: —")
  assert_true(retention_modified_text(1797800000L).has_prefix("modified: 20"))
  let result = {
    bytes_freed: 2560.0,
    cutoff: 1797810000L,
    days: 14,
    errors: [],
    removed: ["ephemeral/a", "ephemeral/b"],
  }
  assert_eq(
    retention_result_summary_text(result),
    "removed 2 item(s), freed 2.5 KB",
  )
  assert_eq(retention_removed_text(result), "removed: ephemeral/a, ephemeral/b")
  assert_eq(retention_errors_text(result), "errors: none")
  let (ok_text, ok) = retention_prune_notice(result)
  assert_true(ok)
  assert_true(ok_text.contains("removed 2 item(s)"))
  assert_true(ok_text.contains("2.5 KB"))
  let failed = {
    bytes_freed: 0.0,
    cutoff: 1797810000L,
    days: 14,
    errors: ["could not remove ephemeral/a: denied"],
    removed: [],
  }
  assert_eq(retention_removed_text(failed), "removed: none")
  assert_eq(
    retention_errors_text(failed),
    "errors: could not remove ephemeral/a: denied",
  )
  let (error_text, error_ok) = retention_prune_notice(failed)
  assert_false(error_ok)
  assert_true(error_text.contains("finished with errors"))
  assert_true(error_text.contains("denied"))
}
