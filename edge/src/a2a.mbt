//! A2A adapter: one agent card, one task executor, the same limes session runner.
//!
//! The executor emits Working, one result artifact and Completed. It never selects a model,
//! a tool or a plan; the limes session does that.

///|
pub(all) struct LimesA2aExecutor {
  runner : TaskRunner
}

///|
pub fn LimesA2aExecutor::new(runner : TaskRunner) -> LimesA2aExecutor {
  { runner, }
}

///|
impl @moona2a.Executor for LimesA2aExecutor with fn execute(self, ctx, out) {
  out.emit(ctx.status(@moona2a.Working))
  let task = ctx.message.text()
  if task.trim().length() == 0 {
    out.emit(ctx.status(@moona2a.Failed))
    return
  }
  let result = self.runner.run(task) catch {
    _ => {
      out.emit(ctx.status(@moona2a.Failed))
      return
    }
  }
  out.emit(ctx.artifact(@moona2a.Artifact::text("result", result.text)))
  out.emit(ctx.status(@moona2a.Completed))
}

///|
impl @moona2a.Executor for LimesA2aExecutor with fn cancel(self, _task_id) {
  ignore(self)
  ()
}

///|
pub fn a2a_server(runner : TaskRunner, public_url : String) -> @moona2a.Server {
  let card = @moona2a.AgentCard::new(
    "limes",
    "A limes task boundary exposed over the Agent2Agent protocol",
    "0.20.0",
    public_url + "/a2a",
    [
      @moona2a.AgentSkill::new(
        "task",
        "Limes task",
        "Run one task in a fresh limes agent boundary",
        ["limes", "agent"],
      ),
    ],
  )
  @moona2a.Server::new(LimesA2aExecutor::new(runner), card)
}
