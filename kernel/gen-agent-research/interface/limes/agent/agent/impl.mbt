/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/research adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @research.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @research.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @research.version_line()
}
