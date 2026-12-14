// The `research` harness: the same loop, a different policy.
//
// It differs in exactly one way, and it is visible to the model: the description asks it to
// scope the question, gather evidence with parallel and background commands or MCP, read the
// sources it found, outline, synthesise, and cite the paths and URLs it used. The protocol, the
// budget, the memory policy, the human channel and the task lifecycle are the shared loop's —
// a harness is a policy, not a second runtime. Evidence in the workspace beats recollection,
// and the profile makes no typed-embeddings claim: discovery is the commands' and the MCP
// servers' business.

///|
fn profile() -> @loop.Profile {
  {
    name: "research",
    prompt_suffix:
      "You are running under the research harness. Start by scoping the question: say what would count as an answer and what would show it is right. Then gather evidence — use parallel and background commands and the MCP servers you have, read the sources you find instead of skimming their titles, and prefer what the files and pages actually say over what you remember about them. Outline the answer before you write it, then synthesise the evidence into the deliverable. Cite the paths and URLs you used so the next reader can check you. Nothing compacts your memory and nothing retries for you, so keep the sources and the reasoning that connects them in the transcript.",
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
