// The `code-moonbit` harness: CodeAct for this repository's own MoonBit code.
//
// It differs from `code` in exactly one way, visible to the model: the policy names MoonBit
// and the project's own check/build/test commands. The protocol, budget, memory policy,
// human channel and task lifecycle are the shared loop's — a harness is a policy, not a
// second runtime. It is opt-in because the sandbox image does not ship the MoonBit toolchain.

///|
fn profile() -> @loop.Profile {
  {
    name: "code-moonbit",
    prompt_suffix:
      "You are running under the code-moonbit harness. When the task is about MoonBit code in this repository, act by editing and running MoonBit: write or change `.mbt` files, then verify with the project's own commands (`moon check`, `moon test`, `moon build`, or the Makefile target that wraps them), read the compiler/test output, and iterate. Keep changes small and inspectable. If the MoonBit toolchain is not available in this environment, say so plainly and fall back to reading and editing files rather than inventing a passing result. For tasks that are not about MoonBit, use the ordinary shell/Python tools the workspace provides.",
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
