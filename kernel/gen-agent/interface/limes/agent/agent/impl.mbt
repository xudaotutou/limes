/// The generated package holds the component ABI; the loop lives in limes/kernel/agent
/// so it stays ordinary, testable MoonBit.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @agent_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @agent_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @agent_impl.version_line()
}
