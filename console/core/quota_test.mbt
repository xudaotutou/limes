// Black-box tests for the spend-quota summation (ported from quota.rs): only lines carrying
// the optional owner field count, negative costs are clamped and malformed lines are skipped.
// The file-reading cases (a missing, unreadable, directory or non-UTF-8 ledger) live in
// `console/durable/usage_ledger_wbtest.mbt` with the durable reader.

///|
let quota_ledger : String = "{\"ts\":1,\"model\":\"m\",\"cost_usd\":0.25,\"owner\":\"alice\"}\n{\"ts\":2,\"model\":\"m\",\"cost_usd\":9.0}\n{\"ts\":3,\"model\":\"m\",\"cost_usd\":0.5,\"owner\":\"alice\"}\n{\"ts\":4,\"model\":\"m\",\"cost_usd\":null,\"owner\":\"alice\"}\n{\"ts\":5,\"model\":\"m\",\"cost_usd\":2.0,\"owner\":\"bob\"}\n{\"ts\":6,\"model\":\"m\"\n{\"ts\":7,\"model\":\"m\",\"cost_usd\":-5.0,\"owner\":\"alice\"}\n"

///|
test "quota: spend counts only the owner's attributed lines" {
  let alice = @core.sum_spend_text(quota_ledger, "alice")
  assert_eq(alice, 0.75)
  assert_eq(@core.sum_spend_text(quota_ledger, "bob"), 2.0)
  assert_eq(@core.sum_spend_text(quota_ledger, "carol"), 0.0)
}

///|
test "quota: sum_spend takes already-read lines directly" {
  let lines = [
    "{\"cost_usd\":1.5,\"owner\":\"alice\"}", "{\"cost_usd\":0.5,\"owner\":\"alice\"}",
  ]
  assert_eq(@core.sum_spend(lines.iter(), "alice"), 2.0)
  // A non-object JSON value, a string cost and a missing owner are all skipped.
  let odd = [
    "[]", "{\"cost_usd\":\"1.5\",\"owner\":\"alice\"}", "{\"cost_usd\":1.5,\"owner\":7}",
    "{\"cost_usd\":1.5,\"owner\":\"bob\"}",
  ]
  assert_eq(@core.sum_spend(odd.iter(), "alice"), 0.0)
}
