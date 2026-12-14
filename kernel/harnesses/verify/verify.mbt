// The `verify` harness (critic): the same loop, a different policy.
//
// It differs in exactly one way, and it is visible to the model: the description asks it to
// draft, check the draft with a real test, compiler, search or execution run through its own
// commands, read the actual result and revise, and only claim done when the evidence is in the
// workspace. The protocol, the budget, the memory policy, the human channel and the task
// lifecycle are the shared loop's — a harness is a policy, not a second runtime. Nothing here
// adds host-side compaction or an automatic retry: the evidence is the guest's own commands.

///|
fn profile() -> @loop.Profile {
  {
    name: "verify",
    prompt_suffix:
      "You are running under the verify harness. Work as the critic of your own answer: draft a solution, then verify it with the strongest real evidence your commands can produce — run the tests, run the compiler or type checker, search the tree, execute the program — and read the result before you revise. A claim with no command behind it is a guess; prefer the draft the evidence supports over the draft you like. Only say the task is done when the evidence is in the workspace: the test that passes, the build that succeeds, the file that contains the expected output. Nothing compacts your memory and nothing retries for you, so keep the evidence, and the reason it settles the question, in the transcript.",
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
