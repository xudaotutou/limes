///|
/// `GET /api/sessions/{id}/journal` — read-only durable facts for one session (ADR 0037).
///
/// The host owns `<home>/sessions/<id>/journal.jsonl` and
/// `<home>/sessions/<id>/checkpoints/latest.json`; `console/durable` is the read model over
/// them (facts: events, summary, unknown started operations, checkpoint verification
/// state, warnings). This handler only resolves the session and projects those facts:
///
/// - authentication (401), the GET-only method rule (405 `Allow: GET`) and exact path
///   matching already ran in `dispatch`/`routes`;
/// - the session id is validated like every session route (400 on a malformed id);
/// - `resolve_session` is the same helper `/events` uses, so an unknown id is the same
///   404 (`no session with id "..."`), and a launch-only record with no local session
///   directory is a known session whose facts read as `available: false`;
/// - nothing is written and no audit row is recorded: the journal/checkpoint/transcript are
///   read as bytes and never repaired, and the endpoint makes no retry, replay, resume or
///   recommendation decision. The response is the `console/durable` JSON projection.
async fn handle_session_journal(
  state : ServerState,
  id : String,
) -> Result[ApiReply, ApiError] {
  match resolve_session(state, id) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let facts = @durable.read_session_journal(state.config.home, id)
  Ok(reply(200, facts.to_json()))
}
