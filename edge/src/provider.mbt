//! The moonmuse provider adapter. Each chat request becomes one limes session; the edge
//! only transports the conversation and returns the session's own final message. It adds no
//! planner, no memory policy and no tool selection.

///|
pub(all) struct LimesProvider {
  runner : TaskRunner
}

///|
pub fn LimesProvider::new(runner : TaskRunner) -> LimesProvider {
  { runner, }
}

///|
fn model_override(runner : TaskRunner, model : String) -> TaskRunner {
  if model.trim().length() > 0 && model != "limes" {
    runner.with_model(model)
  } else {
    runner
  }
}

///|
async fn LimesProvider::complete(
  self : LimesProvider,
  request : @moonmuse.Request,
) -> @moonmuse.Reply raise @moonmuse.LlmError {
  let task = conversation_text(request.messages)
  if task.trim().length() == 0 {
    raise @moonmuse.Unsupported(
      "the chat request contains no text to run as a limes task",
    )
  }
  let result = model_override(self.runner, request.model).run(task) catch {
    error => raise @moonmuse.Unsupported(error.message())
  }
  let input = result.input_tokens.unwrap_or(0)
  let output = result.output_tokens.unwrap_or(0)
  let cached = result.cached_tokens.unwrap_or(0)
  @moonmuse.Reply::new(
    @moonmuse.Message::assistant(result.text),
    usage=@moonmuse.Usage::new(input, output, cached~),
  )
}

///|
pub impl @moonmuse.Provider for LimesProvider with fn chat(self, request) {
  self.complete(request)
}

///|
pub impl @moonmuse.Provider for LimesProvider with fn stream(
  self,
  request,
  on_delta,
) {
  let reply = self.complete(request)
  let text = reply.text()
  on_delta(@moonmuse.Delta::Text(text))
  on_delta(
    @moonmuse.Delta::Done(
      @moonmuse.Reply::new(
        reply.message,
        finish=reply.finish,
        usage=reply.usage,
        raw=reply.raw,
      ),
    ),
  )
  reply
}

///|
pub impl @moonmuse.Provider for LimesProvider with fn embed(
  self,
  _model,
  _inputs,
) {
  ignore(self)
  raise @moonmuse.Unsupported("the limes edge does not expose embeddings")
}

///|
pub impl @moonmuse.Provider for LimesProvider with fn models(self) {
  ignore(self)
  [
    @moonmuse.ModelInfo::new("limes", capabilities=[
      @moonmuse.Chat,
      @moonmuse.Tools,
      @moonmuse.Reasoning,
    ]),
  ]
}
