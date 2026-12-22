/// White-box tests for the ADR 0033 operator Proposals helpers in `proposals.mbt`: the
/// requested-permissions emptiness/formatting rules, tolerant parsing of `GET
/// /api/tool-proposals`, action request bodies, labels/timestamps and the Freehand copy.
///
/// White-box because these are package-private, like `parsing_wbtest.mbt` and
/// `files_wbtest.mbt`. Everything here is a pure function of its arguments: no `@js`, no DOM,
/// no `fetch`, so the suite runs offline. The view, actions and 401/error/repaint behaviour are
/// covered by `ui/test/wire.test.mjs` (jsdom).

///|
test "permissions_empty: pure-compute grammar, unknown keys are capability-bearing" {
  // `{}` and the full forge empty object are pure compute.
  assert_true(permissions_empty(parse_json("{}")))
  assert_true(
    permissions_empty(
      parse_json(
        "{\"fs\":{\"read\":[],\"write\":[]},\"net\":{\"dns\":[],\"connect\":[],\"bind\":[]},\"env\":{\"from_host\":[],\"required_from_host\":[],\"set\":{}},\"process\":{\"spawn\":false}}",
      ),
    ),
  )
  // Absent/empty sub-objects are empty too.
  assert_true(permissions_empty(parse_json("{\"fs\":{}}")))
  assert_true(permissions_empty(parse_json("{\"net\":{}}")))
  assert_true(permissions_empty(parse_json("{\"env\":{\"set\":{}}}")))
  assert_true(permissions_empty(parse_json("{\"process\":{\"spawn\":false}}")))
  // Any non-empty capability list, env.set entry or process.spawn true is a real request.
  assert_false(
    permissions_empty(parse_json("{\"fs\":{\"read\":[\"/data/a\"]}}")),
  )
  assert_false(
    permissions_empty(parse_json("{\"fs\":{\"write\":[\"/tmp/x\"]}}")),
  )
  assert_false(
    permissions_empty(
      parse_json("{\"net\":{\"connect\":[\"api.example.com:443\"]}}"),
    ),
  )
  assert_false(
    permissions_empty(parse_json("{\"net\":{\"bind\":[\"0.0.0.0:80\"]}}")),
  )
  assert_false(
    permissions_empty(parse_json("{\"env\":{\"from_host\":[\"HOME\"]}}")),
  )
  assert_false(
    permissions_empty(parse_json("{\"env\":{\"set\":{\"K\":\"v\"}}}")),
  )
  assert_false(permissions_empty(parse_json("{\"process\":{\"spawn\":true}}")))
  // Unknown top-level or nested keys count as capability-bearing even when empty, matching
  // the console's permissions_empty: never label an unrecognised request "pure compute".
  assert_false(permissions_empty(parse_json("{\"exec\":{}}")))
  assert_false(permissions_empty(parse_json("{\"fs\":{\"extra\":[]}}")))
  assert_false(permissions_empty(parse_json("{\"net\":{\"ssh\":[]}}")))
  assert_false(permissions_empty(parse_json("{\"env\":{\"read\":[\"X\"]}}")))
  assert_false(permissions_empty(parse_json("{\"process\":{\"exec\":false}}")))
  // Wrong shapes are not silently treated as empty.
  assert_false(permissions_empty(parse_json("{\"fs\":[]}")))
  assert_false(
    permissions_empty(parse_json("{\"process\":{\"spawn\":\"no\"}}")),
  )
  assert_false(permissions_empty(parse_json("[]")))
  assert_false(permissions_empty(parse_json("null")))
}

///|
test "permissions_text: none (pure compute) or compact JSON, never [object Object]" {
  assert_eq(permissions_text(parse_json("{}")), "none (pure compute)")
  let full_empty = parse_json(
    "{\"fs\":{\"read\":[],\"write\":[]},\"net\":{\"dns\":[],\"connect\":[],\"bind\":[]},\"env\":{\"from_host\":[],\"required_from_host\":[],\"set\":{}},\"process\":{\"spawn\":false}}",
  )
  assert_eq(permissions_text(full_empty), "none (pure compute)")
  let fs = permissions_text(
    parse_json("{\"fs\":{\"read\":[\"/data/input.txt\"]}}"),
  )
  assert_true(fs.contains("\"fs\""))
  assert_true(fs.contains("\"read\""))
  assert_true(fs.contains("/data/input.txt"))
  assert_false(fs.contains("[object Object]"))
  let net = permissions_text(
    parse_json(
      "{\"net\":{\"connect\":[\"api.example.com:443\"]},\"process\":{\"spawn\":false}}",
    ),
  )
  assert_true(net.contains("api.example.com:443"))
  assert_true(net.contains("process"))
  assert_false(net.contains("[object Object]"))
}

///|
test "parse_tool_proposals: fields, formatting, null handling and tolerance" {
  let list = parse_tool_proposals(
    "{\"tools\":[" +
    "{\"id\":\"tl_a\",\"name\":\"pure\",\"version\":\"0.1.0\",\"description\":\"pure compute\"," +
    "\"status\":\"active\",\"scope\":\"session\",\"session_id\":\"s1\"," +
    "\"requested_permissions\":{},\"validation\":{\"ok\":true}," +
    "\"created_at\":1797812000,\"activated_at\":1797812100,\"revoked_at\":null,\"served\":true}," +
    "{\"id\":\"tl_b\",\"name\":\"net_tool\",\"version\":\"1.0.0\",\"description\":\"\"," +
    "\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s2\"," +
    "\"requested_permissions\":{\"net\":{\"connect\":[\"api.example.com:443\"]}}," +
    "\"validation\":null,\"created_at\":1797812001,\"activated_at\":null,\"revoked_at\":null," +
    "\"served\":false}," +
    "{\"id\":\"tl_c\",\"name\":\"old\",\"version\":\"0.0.1\",\"description\":\"\"," +
    "\"status\":\"rejected\",\"scope\":\"shared\",\"session_id\":null," +
    "\"requested_permissions\":{\"fs\":{\"write\":[\"/tmp/x\"]}},\"validation\":null," +
    "\"created_at\":1797812002,\"activated_at\":null,\"revoked_at\":null,\"served\":false}," +
    "{\"id\":\"tl_d\",\"name\":\"gone\",\"version\":\"0.2.0\",\"description\":\"\"," +
    "\"status\":\"revoked\",\"scope\":\"shared\",\"session_id\":\"s3\"," +
    "\"requested_permissions\":{\"env\":{\"set\":{\"A\":\"b\"}}}," +
    "\"validation\":{\"ok\":false},\"created_at\":1797812003,\"activated_at\":1797812100," +
    "\"revoked_at\":1797812200,\"served\":false}]}",
  )
  assert_eq(list.length(), 4)
  // Order is the API's (newest first); nothing is sorted or filtered here.
  assert_eq(list[0].id, "tl_a")
  assert_eq(list[0].name, "pure")
  assert_eq(list[0].version, "0.1.0")
  assert_eq(list[0].description, "pure compute")
  assert_eq(list[0].status, "active")
  assert_eq(list[0].scope, "session")
  assert_eq(list[0].session_id, "s1")
  assert_eq(list[0].permissions, "none (pure compute)")
  assert_true(list[0].has_validation)
  assert_eq(list[0].created_at, "2026-12-21 00:13 UTC")
  assert_eq(list[0].activated_at, "2026-12-21 00:15 UTC")
  assert_eq(list[0].revoked_at, "")
  assert_true(list[0].served)
  // Pending capability request: compact JSON summary, no validation record, nullable times "".
  assert_eq(list[1].status, "pending")
  assert_eq(list[1].session_id, "s2")
  assert_true(list[1].permissions.contains("net"))
  assert_true(list[1].permissions.contains("api.example.com:443"))
  assert_false(list[1].has_validation)
  assert_eq(list[1].activated_at, "")
  assert_eq(list[1].revoked_at, "")
  assert_false(list[1].served)
  // A null session_id is "" (no proposing session); rejected has only the created time.
  assert_eq(list[2].session_id, "")
  assert_eq(list[2].scope, "shared")
  assert_eq(list[2].status, "rejected")
  assert_eq(proposal_times_text(list[2]), "created 2026-12-21 00:13 UTC")
  // Revoked keeps every timestamp the API sent.
  assert_eq(list[3].session_id, "s3")
  assert_eq(list[3].activated_at, "2026-12-21 00:15 UTC")
  assert_eq(list[3].revoked_at, "2026-12-21 00:16 UTC")
  assert_true(
    proposal_times_text(list[3]) ==
    "created 2026-12-21 00:13 UTC · activated 2026-12-21 00:15 UTC · revoked 2026-12-21 00:16 UTC",
  )
  // Draft defaults follow each proposal: a shared-scope row that still names its proposing
  // session defaults the grant select to session; reasons start blank.
  assert_eq(
    proposal_carry_scopes([], [], list).join(","),
    "session,session,shared,session",
  )
  assert_eq(proposal_carry_reasons([], [], list).join(","), ",,,")
  // A bare array and tolerant rows: missing fields default, no permissions = pure compute,
  // absent validation = not recorded.
  let bare = parse_tool_proposals(
    "[{\"id\":\"tl_x\",\"name\":\"x\"},{\"id\":\"tl_y\",\"requested_permissions\":null}]",
  )
  assert_eq(bare.length(), 2)
  assert_eq(bare[0].status, "")
  assert_eq(bare[0].scope, "")
  assert_eq(bare[0].session_id, "")
  assert_eq(bare[0].permissions, "none (pure compute)")
  assert_false(bare[0].has_validation)
  assert_eq(bare[0].created_at, "")
  assert_false(bare[0].served)
  assert_eq(bare[1].permissions, "none (pure compute)")
  // Malformed or missing lists are empty, never an error.
  assert_eq(parse_tool_proposals("{}").length(), 0)
  assert_eq(parse_tool_proposals("{\"tools\":\"none\"}").length(), 0)
  assert_eq(parse_tool_proposals("not json").length(), 0)
  assert_eq(parse_tool_proposals("[]").length(), 0)
}

///|
test "action bodies: grant scope, optional reject reason and revoke" {
  // Grant always sends an explicit scope; unknown values fall back to the API default.
  assert_eq(grant_body("session"), "{\"scope\":\"session\"}")
  assert_eq(grant_body("shared"), "{\"scope\":\"shared\"}")
  assert_eq(grant_body("anything-else"), "{\"scope\":\"session\"}")
  assert_eq(normalize_grant_scope("shared"), "shared")
  assert_eq(normalize_grant_scope("session"), "session")
  assert_eq(normalize_grant_scope(""), "session")
  // A blank/whitespace reject reason sends {}; a non-blank one is trimmed and sent.
  assert_eq(reject_body(""), "{}")
  assert_eq(reject_body("   "), "{}")
  assert_eq(reject_body("not needed here"), "{\"reason\":\"not needed here\"}")
  assert_eq(reject_body("  spaced  "), "{\"reason\":\"spaced\"}")
  assert_eq(reject_body("two\nlines"), "{\"reason\":\"two\\nlines\"}")
  let escaped = parse_json(reject_body("a\"b\\c"))
  assert_eq(json_string(escaped, "reason"), "a\"b\\c")
  // Revoke carries no arguments.
  assert_eq(revoke_body(), "{}")
}

///|
test "action errors: status + console sentence, transport failures, action wording" {
  // Each action names what failed; the console's JSON error string is shown verbatim.
  assert_eq(
    proposal_action_error(
      "grant", 500, "{\"error\":\"could not grant the tool: SQLite is busy\"}",
    ),
    "could not grant capabilities (HTTP 500): could not grant the tool: SQLite is busy",
  )
  assert_eq(
    proposal_action_error(
      "reject", 409, "{\"error\":\"tool \\\"tl_a\\\" is not pending (status \\\"active\\\"); only a pending tool can be rejected\"}",
    ),
    "could not reject the proposal (HTTP 409): tool \"tl_a\" is not pending (status \"active\"); only a pending tool can be rejected",
  )
  assert_eq(
    proposal_action_error(
      "revoke", 404, "{\"error\":\"no tool with id \\\"tl_a\\\"\"}",
    ),
    "could not revoke the tool (HTTP 404): no tool with id \"tl_a\"",
  )
  // A non-JSON body (a proxy page, an empty body) is passed through rather than dropped.
  assert_eq(
    proposal_action_error("grant", 502, "<html>bad gateway</html>"),
    "could not grant capabilities (HTTP 502): <html>bad gateway</html>",
  )
  assert_eq(
    proposal_action_error("grant", 500, ""),
    "could not grant capabilities (HTTP 500): ",
  )
  // Transport failures carry the message and no HTTP status.
  assert_eq(
    proposal_network_error("reject", "network error: connection refused"),
    "could not reject the proposal: network error: connection refused",
  )
  assert_eq(
    proposal_network_error("revoke", "timed out"),
    "could not revoke the tool: timed out",
  )
  assert_eq(proposal_action_what("grant"), "grant capabilities")
  assert_eq(proposal_action_what("reject"), "reject the proposal")
  assert_eq(proposal_action_what("revoke"), "revoke the tool")
}

///|
test "labels and facts for cards and notices" {
  let pure = parse_tool_proposals(
      "[{\"id\":\"tl_a\",\"name\":\"pure\",\"version\":\"0.1.0\",\"status\":\"active\",\"scope\":\"session\",\"session_id\":\"s1\",\"requested_permissions\":{},\"served\":true}]",
    )[0]
  assert_eq(proposal_label(pure), "pure v0.1.0")
  assert_eq(proposal_status_text("pending"), "pending")
  assert_eq(proposal_status_text("active"), "active")
  assert_eq(proposal_status_text("rejected"), "rejected")
  assert_eq(proposal_status_text("revoked"), "revoked")
  assert_eq(proposal_status_text(""), "unknown")
  assert_eq(proposal_scope_label("shared", "s1"), "shared")
  assert_eq(proposal_scope_label("session", "s1"), "session s1")
  assert_eq(proposal_scope_label("session", ""), "session")
  assert_eq(proposal_scope_label("", ""), "unknown")
  assert_eq(proposal_scope_label("weird", "s1"), "weird")
  assert_eq(proposal_session_text("s1"), "proposing session: s1")
  assert_eq(proposal_session_text(""), "no proposing session")
  assert_eq(proposal_validation_text(true), "validation recorded")
  assert_eq(proposal_validation_text(false), "no validation record")
  // Served is a fact with the setup hint when the operator has not provisioned the toolhost.
  assert_eq(proposal_served_text(true), "Served")
  assert_eq(
    proposal_served_text(false),
    "Not served: set LIMES_TOOLHOST_URL and run the toolhost's --tools-dir (see docs)",
  )
  // A blank version prints just the name.
  let no_version = parse_tool_proposals(
      "[{\"id\":\"tl_b\",\"name\":\"plain\"}]",
    )[0]
  assert_eq(proposal_label(no_version), "plain")
  // A pending row has only the created time; no rejection time is invented.
  let pending = parse_tool_proposals(
      "[{\"id\":\"tl_c\",\"name\":\"p\",\"version\":\"1\",\"status\":\"pending\",\"created_at\":1797812000}]",
    )[0]
  assert_eq(proposal_times_text(pending), "created 2026-12-21 00:13 UTC")
}

///|
test "per-card drafts: replace_string_at and string_at by index" {
  assert_eq(replace_string_at(["a", "b", "c"], 1, "x").join(","), "a,x,c")
  assert_eq(replace_string_at(["a", "b"], 0, "z").join(","), "z,b")
  assert_eq(replace_string_at(["a", "b"], 9, "z").join(","), "a,b")
  assert_eq(replace_string_at([], 0, "z").length(), 0)
  assert_eq(string_at(["a", "b"], 1, "fallback"), "b")
  assert_eq(string_at(["a", "b"], 5, "fallback"), "fallback")
  assert_eq(string_at([], 0, "fallback"), "fallback")
  assert_eq(string_at(["a"], -1, "fallback"), "fallback")
}

///|
test "in-flight key: action and proposal id, so only the clicked button reports progress" {
  assert_eq(proposal_acting_key("grant", "tl_a"), "grant:tl_a")
  assert_eq(proposal_acting_key("reject", "tl_a"), "reject:tl_a")
  assert_eq(proposal_acting_key("revoke", "tl_b"), "revoke:tl_b")
  // Different actions on the same card never collide, and neither does the empty idle key.
  assert_true(
    proposal_acting_key("grant", "tl_a") !=
    proposal_acting_key("reject", "tl_a"),
  )
  assert_true(proposal_acting_key("grant", "tl_a") != "")
}

///|
test "draft carry: scopes and reasons follow the proposal id across a reload" {
  let old_list = parse_tool_proposals(
    "[{\"id\":\"tl_a\",\"name\":\"a\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s1\"}," +
    "{\"id\":\"tl_b\",\"name\":\"b\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s2\"}," +
    "{\"id\":\"tl_c\",\"name\":\"c\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"shared\",\"session_id\":null}]",
  )
  assert_eq(find_proposal_index(old_list, "tl_b"), 1)
  assert_eq(find_proposal_index(old_list, "missing"), -1)
  // User chose shared on a and typed a reason on b; then a's grant reloads the list (a is now
  // active, c is still pending, a new d appears). Drafts follow their ids.
  let new_list = parse_tool_proposals(
    "[{\"id\":\"tl_a\",\"name\":\"a\",\"version\":\"1\",\"status\":\"active\",\"scope\":\"shared\",\"session_id\":\"s1\"}," +
    "{\"id\":\"tl_b\",\"name\":\"b\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s2\"}," +
    "{\"id\":\"tl_c\",\"name\":\"c\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"shared\",\"session_id\":null}," +
    "{\"id\":\"tl_d\",\"name\":\"d\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s4\"}]",
  )
  let new_scopes = proposal_carry_scopes(
    old_list,
    ["shared", "session", "shared"],
    new_list,
  )
  assert_eq(new_scopes.join(","), "shared,session,shared,session")
  let new_reasons = proposal_carry_reasons(
    old_list,
    ["", "keep this", ""],
    new_list,
  )
  assert_eq(new_reasons.join(","), ",keep this,,")
  // Reordered rows still carry by id, never by old position.
  let reordered = parse_tool_proposals(
    "[{\"id\":\"tl_c\",\"name\":\"c\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"shared\",\"session_id\":null}," +
    "{\"id\":\"tl_a\",\"name\":\"a\",\"version\":\"1\",\"status\":\"pending\",\"scope\":\"session\",\"session_id\":\"s1\"}]",
  )
  assert_eq(
    proposal_carry_scopes(old_list, ["shared", "session", "shared"], reordered).join(
      ",",
    ),
    "shared,shared",
  )
  assert_eq(
    proposal_carry_reasons(old_list, ["", "keep this", ""], reordered).join(","),
    ",",
  )
  // An invalid/missing old draft falls back: session when the proposal names one, else shared.
  assert_eq(
    proposal_carry_scopes(old_list, ["bogus", "", "bogus"], old_list).join(","),
    "session,session,shared",
  )
  assert_eq(
    proposal_carry_scopes([], [], old_list).join(","),
    "session,session,shared",
  )
  assert_eq(proposal_carry_reasons([], [], old_list).join(","), ",,")
  // Carrying an empty draft list (e.g. after reopening the view) yields the defaults.
  assert_eq(
    proposal_carry_scopes(old_list, [], old_list).join(","),
    "session,session,shared",
  )
}

///|
test "Freehand copy: facts and capability grants, never a quality verdict" {
  let hint = proposals_hint_text()
  assert_true(hint.contains("Model-proposed tools"))
  assert_true(
    hint.contains(
      "Pure-compute tools with no capability requests auto-activate",
    ),
  )
  assert_true(hint.contains("capability grant"))
  assert_true(hint.contains("not whether the abstraction is worth keeping"))
  assert_true(hint.contains("No tool is selected or injected automatically"))
  // No recommendation/ranking language and no "approve this tool" quality framing.
  let lower = hint.to_lower()
  assert_false(lower.contains("recommend"))
  assert_false(lower.contains("approve this tool"))
  assert_false(lower.contains("best tool"))
  assert_eq(
    proposals_empty_text(),
    "No tool proposals yet. A model in a builder session can propose one with limes_control/tool.propose.",
  )
}
