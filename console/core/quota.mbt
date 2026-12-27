// The spend quota: what the gateway's ledger says one owner has spent.
//
// The console may decide *who may spend and how much* (platform authority, ADR 0006) but the
// amount itself is the gateway's evidence — usage.jsonl, written outside the sandbox, not
// meta.json (docs/audit.md). This module owns the pure summation over the ledger's text; the
// file read lives in `console/durable/usage_ledger.mbt` (ADR 0037: core's remaining
// filesystem reads move to the durable layer), and the server composes
// `@durable.read_usage_ledger` with `sum_spend_text`:
//
// - The file is LIMES_AUDIT_FILE, or $LIMES_HOME/audit/usage.jsonl when the variable is
//   unset — the same variable the gateway writes with.
// - A line counts toward a user only when it carries "owner": "<user>". That field is
//   **optional** by contract: older ledgers and deployments without attribution do not have
//   it, and a line without an owner is skipped rather than guessed at. So a spend quota can
//   be exact (every line attributed), under-count (some lines unattributed) or useless (no
//   line attributed) — never *over*-count, and the API's 403 says the number it used.
// - Malformed lines are skipped, like every other reader of this file. The ledger's own
//   verifier (limes-audit) is what decides whether a chain is intact; the console only needs
//   a number, and refusing to start a session because one line is torn would make an audit
//   problem into an outage.
//
// ## How much this can be trusted
//
// It is a platform guardrail, not forensic accounting. The gateway writes the key, and per
// session the ledger typically lives on a volume that disappears with the session; a
// deployment that wants the spend quota to mean anything must ship each Pod's ledger to one
// file (see docs/audit.md). The count also depends on the gateway recording
// LIMES_LEDGER_OWNER, which the launcher passes and the gateway's ledger writer must copy
// into the line. When those two pieces are missing, the quota reads 0 and enforces nothing —
// documented, not hidden.

///|
/// The sum over already-read lines, split out so it is testable without a filesystem.
///
/// A line counts when it parses as a JSON object whose "owner" is a string equal to owner.
/// A negative cost_usd is a provider correction; it is clamped to zero rather than letting
/// one bad line buy a user unlimited quota. A null or missing cost_usd (the provider did not
/// price the call) is skipped, as limes-audit summary does.
pub fn sum_spend(lines : Iter[String], owner : String) -> Double {
  let mut total = 0.0
  for line in lines {
    let record = @json.parse(line) catch { _ => continue }
    match record {
      @json.Json::Object(map) => {
        // The contract with the gateway: an optional owner string, position-independent.
        let owner_matches = match map.get("owner") {
          Some(@json.Json::String(value)) => value == owner
          _ => false
        }
        if !owner_matches {
          continue
        }
        match map.get("cost_usd") {
          Some(@json.Json::Number(cost, ..)) =>
            if cost.is_finite() && cost > 0.0 {
              total += cost
            }
          _ => ()
        }
      }
      _ => ()
    }
  }
  total
}

///|
/// The sum over the lines of a ledger's text.
pub fn sum_spend_text(text : String, owner : String) -> Double {
  let lines : Array[String] = []
  for line in text.split("\n") {
    lines.push(line.to_owned())
  }
  sum_spend(lines.iter(), owner)
}
