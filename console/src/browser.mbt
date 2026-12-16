///|
/// Best-effort browser launch for `start`. The base URL is the only argument, so the
/// console token never reaches the opener's argv or its environment.

///|
/// Spawn the platform browser opener detached at `url`. No-op when no opener is
/// installed; every failure is ignored because the URL is printed on stdout anyway.
/// The child receives the filtered environment (no console token, provider key or
/// gateway key) and the URL is the only argument.
pub async fn open_browser(url : String) -> Unit {
  let platform = @launcher.host_platform()
  let (program, args) = browser_command(platform, url)
  let cwd = current_working_dir()
  let all_args = @env.args()
  let self_name = if all_args.length() > 0 { all_args[0] } else { "" }
  let get = fn(name : String) -> String? { @env.get_env_var(name) }
  let exe_dir = executable_dir(self_name, cwd, get, platform)
  let resolved = match find_command_path(program, cwd, exe_dir, get, platform) {
    Some(path) => path
    None => return
  }
  let env = @launcher.filtered_env()
  try {
    let proc = @process.spawn_orphan(
      resolved,
      args,
      extra_env=env,
      inherit_env=false,
      stdin=Empty,
      stdout=Discard,
      stderr=Discard,
    )
    // Closing the handle releases our bookkeeping; it does not terminate the browser.
    proc.close()
  } catch {
    _ => ()
  }
}
