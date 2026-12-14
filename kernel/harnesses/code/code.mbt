// The `code` harness (CodeAct): the same loop, a different policy.
//
// It differs in exactly one way, and it is visible to the model: the description asks it to
// act by writing code to a file and running it, so one inspected script replaces a chain of
// single-purpose commands. The protocol, the budget, the memory policy, the human channel
// and the task lifecycle are the shared loop's — a harness is a policy, not a second
// runtime.

///|
fn profile() -> @loop.Profile {
  {
    name: "code",
    prompt_suffix:
      "You are running under the code harness. Represent actions as code: write a small script to a file in the workspace, execute it, and inspect its output before deciding the next step. Prefer one code action that does a whole piece of work over many single-purpose shell round-trips, and when a script fails, edit it and run it again instead of starting over. Keep the scripts and the artifacts they produce in the workspace so the work stays inspectable.",
    checkpoint_every: 0,
  }
}

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @loop.run(task, background_group, profile())
}

///|
pub fn system_prompt() -> String {
  @loop.system_prompt(profile())
}

///|
pub fn version_line() -> String {
  @loop.version_line()
}
