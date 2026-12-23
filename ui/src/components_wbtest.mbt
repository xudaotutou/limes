///|
/// White-box tests for the pure part of the shared fine-grained components: the idle/in-flight
/// button wording. Everything else in `components.mbt` is DOM construction and is exercised
/// end-to-end by `ui/test/wire.test.mjs` (jsdom).

///|
test "action_label: idle wording, in-flight wording and empty strings" {
  assert_eq(action_label(false, "Delete", "Deleting…"), "Delete")
  assert_eq(action_label(true, "Delete", "Deleting…"), "Deleting…")
  assert_eq(action_label(false, "Start", "Starting…"), "Start")
  assert_eq(action_label(true, "Start", "Starting…"), "Starting…")
  assert_eq(action_label(false, "", ""), "")
  assert_eq(action_label(true, "", "Working…"), "Working…")
}

///|
test "aria_bool: tab/boolean ARIA wording" {
  assert_eq(aria_bool(true), "true")
  assert_eq(aria_bool(false), "false")
}
