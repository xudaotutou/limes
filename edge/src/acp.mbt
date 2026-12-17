//! ACP adapter: an editor talks to limes, limes still owns the loop.
//!
//! Each ACP prompt is one limes task. The adapter forwards the prompt text, waits for the
//! session's final model message, and reports it as one AgentMessageChunk. It does not
//! choose tools, files, terminals or a plan.

///|
pub(all) struct LimesAcpAgent {
  runner : TaskRunner
  mut next_session : Int32
}

///|
pub fn LimesAcpAgent::new(runner : TaskRunner) -> LimesAcpAgent {
  { runner, next_session: 0, }
}

///|
fn prompt_text(blocks : Array[@moonacp.ContentBlock]) -> String {
  let parts : Array[String] = []
  for block in blocks {
    match block {
      @moonacp.ContentBlock::Text(text) =>
        if text.text.length() > 0 {
          parts.push(text.text)
        }
      _ => ()
    }
  }
  parts.join("\n")
}

///|
impl @moonacp.Agent for LimesAcpAgent with fn initialize(self, request) {
  ignore(self)
  ignore(request)
  @moonacp.Initialized::new()
}

///|
impl @moonacp.Agent for LimesAcpAgent with fn new_session(self, request) {
  ignore(request)
  self.next_session = self.next_session + 1
  {
    session_id: "limes-acp-" + self.next_session.to_string(),
    modes: None,
    config_options: None,
    meta: None,
  }
}

///|
impl @moonacp.Agent for LimesAcpAgent with fn prompt(self, request, session) {
  let task = prompt_text(request.prompt)
  if task.trim().length() == 0 {
    raise @moonacp.Refused::new(
      @moonacp.invalid_params, "the ACP prompt contains no text",
    )
  }
  let result = self.runner.run(task) catch {
    error =>
      raise @moonacp.Refused::new(@moonacp.internal_error, error.message())
  }
  session.update(
    @moonacp.SessionUpdate::AgentMessageChunk({
      content: @moonacp.ContentBlock::Text({
        text: result.text,
        annotations: None,
        meta: None,
      }),
      message_id: None,
      meta: None,
    }),
  )
  @moonacp.StopReason::EndTurn
}

///|
impl @moonacp.Agent for LimesAcpAgent with fn cancel(self, _id) {
  ignore(self)
  ()
}
