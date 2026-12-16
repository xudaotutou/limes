///|
/// Child-process execution for the launcher: filtered environment, optional stdin
/// (the Kubernetes manifest never travels on argv) and an optional hard timeout.
///
/// The provider key is never placed on a command line. Callers pass an environment
/// map from `filtered_env()` (plus `LIMES_API_KEY` only for the gateway's local
/// runtime child) and `inherit_env=false` so nothing ambient can leak in.

///|
#derive(Eq, Debug)
pub(all) struct CommandOutput {
  exit_code : Int32
  stdout : String
  stderr : String
}

///|
async fn run_simple(
  program : String,
  args : Array[String],
  env : Map[String, String],
) -> Result[CommandOutput, String] {
  let result = @process.run(
    program,
    args,
    extra_env=env,
    inherit_env=false,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    error => return Err(error.to_string())
  }
  Ok(CommandOutput::{
    exit_code: result.exit_code,
    stdout: @utf8.decode_lossy(result.stdout_binary()),
    stderr: @utf8.decode_lossy(result.stderr_binary()),
  })
}

///|
async fn run_with_input(
  program : String,
  args : Array[String],
  env : Map[String, String],
  input : String,
) -> Result[CommandOutput, String] {
  let stdout_parts : Array[String] = [""]
  let stderr_parts : Array[String] = [""]
  let exit_codes : Array[Int32] = [0]
  let failed = try {
    @async.with_task_group(group => {
      let child = @process.spawn(
        group,
        program,
        args,
        extra_env=env,
        inherit_env=false,
        stdin=FeedFromParent,
        stdout=Collect,
        stderr=Collect,
        cancel_handler=@process.hard_cancel(),
      )
      group.spawn_bg(() => {
        defer child.stdin.close()
        child.stdin.text.write(input) catch {
          _ => ()
        }
      })
      group.spawn_bg(() => {
        defer child.stdout.close()
        stdout_parts[0] = child.stdout.text.read_all() catch { _ => "" }
      })
      group.spawn_bg(() => {
        defer child.stderr.close()
        stderr_parts[0] = child.stderr.text.read_all() catch { _ => "" }
      })
      exit_codes[0] = child.wait()
    })
    None
  } catch {
    error => Some(error.to_string())
  }
  match failed {
    Some(error) => Err(error)
    None =>
      Ok(CommandOutput::{
        exit_code: exit_codes[0],
        stdout: stdout_parts[0],
        stderr: stderr_parts[0],
      })
  }
}

///|
/// `ETXTBSY`: the runtime binary is open for writing somewhere while we exec it.
/// Linux refuses `execve` on a file any process holds open for writing, so writing a
/// fake runtime in one concurrent test while another task spawns it, or an operator
/// upgrading podman/kubectl in place, can make one spawn fail transiently. Waiting a
/// few milliseconds and retrying is the right response; a genuinely broken binary
/// still fails after the bounded attempts.
let busy_retries : Int32 = 10

///|
let busy_delay_ms : Int32 = 10

///|
fn is_executable_busy(error : String) -> Bool {
  let lower = error.to_lower()
  lower.contains("text file busy") ||
  lower.contains("etxtbsy") ||
  lower.contains("executable file busy")
}

///|
/// Run `program` with `args` and `env` only (no inherited environment), feeding
/// `stdin_data` when present. `timeout_ms` bounds the whole child; a timeout cancels
/// and then kills it. A spawn failure and a non-zero exit are returned differently:
/// `Err` means the command could not be started or timed out; `Ok` carries any exit
/// code. Windows `.cmd`/`.bat` programs are launched through `cmd.exe /C`.
pub async fn run_program(
  program : String,
  args : Array[String],
  env : Map[String, String],
  stdin_data : String?,
  timeout_ms : Int32?,
) -> Result[CommandOutput, String] {
  let (exe, prefix) = match program_for_command(program, host_platform()) {
    Ok(resolved) => resolved
    Err(error) => return Err(error)
  }
  let full_args : Array[String] = []
  for item in prefix {
    full_args.push(item)
  }
  for item in args {
    full_args.push(item)
  }
  let action = () => {
    match stdin_data {
      Some(input) => run_with_input(exe, full_args, env, input)
      None => run_simple(exe, full_args, env)
    }
  }
  let mut attempt = 0
  while true {
    let outcome = match timeout_ms {
      None => action()
      Some(ms) =>
        @async.with_timeout(ms, action) catch {
          _ => Err("command timed out after \{ms}ms")
        }
    }
    match outcome {
      Err(error) if is_executable_busy(error) && attempt + 1 < busy_retries => {
        attempt += 1
        @async.sleep(busy_delay_ms)
      }
      other => return other
    }
  }
  Err("unreachable")
}

///|
/// Format a failed child invocation the way the Rust launcher's `run_checked` does:
/// `"cmd" subcommand failed (exit status: N): <tail of stderr, or stdout>`.
pub fn failure_message(
  command : String,
  subcommand : String,
  output : CommandOutput,
) -> String {
  let stderr = output.stderr.trim().to_owned()
  let stdout = output.stdout.trim().to_owned()
  let detail = if stderr.length() == 0 {
    tail(stdout, 2000)
  } else {
    tail(stderr, 2000)
  }
  "\{debug_quote(command)} \{subcommand} failed (exit status: \{output.exit_code}): \{detail}"
}

///|
/// Run a command and turn a non-zero exit into an error with its stderr (or stdout)
/// attached. Formats the first argument as the runtime subcommand, like the Rust
/// launcher's `run_checked`.
pub async fn run_checked(
  command : String,
  args : Array[String],
  env : Map[String, String],
  stdin_data : String?,
  timeout_ms : Int32?,
) -> Result[Unit, String] {
  let output = match run_program(command, args, env, stdin_data, timeout_ms) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if output.exit_code == 0 {
    return Ok(())
  }
  let stderr = output.stderr.trim().to_owned()
  let stdout = output.stdout.trim().to_owned()
  let detail = if stderr.length() == 0 {
    tail(stdout, 2000)
  } else {
    tail(stderr, 2000)
  }
  let subcommand = if args.length() > 0 { args[0] } else { "" }
  Err(
    "\{debug_quote(command)} \{subcommand} failed (exit status: \{output.exit_code}): \{detail}",
  )
}

///|
/// True when `command` names an executable file, checked the way `execvp` looks on
/// PATH (Windows also tries `.exe`, `.cmd` and `.bat`).
pub async fn command_available(command : String) -> Bool {
  let platform = host_platform()
  let resolved = match program_for_command(command, platform) {
    Ok((_, prefix)) if prefix.length() > 0 => prefix[1]
    Ok((program, _)) => program
    Err(_) => command
  }
  if resolved.contains("/") || resolved.contains("\\") {
    return is_executable_file(resolved)
  }
  let path = match @env.get_env_var("PATH") {
    Some(value) => value
    None => ""
  }
  let sep = if platform == "windows" { ";" } else { ":" }
  for directory in path.split(sep) {
    let dir = directory.to_owned()
    if dir.length() == 0 {
      continue
    }
    let suffixes : Array[String] = if platform == "windows" {
      ["", ".exe", ".cmd", ".bat"]
    } else {
      [""]
    }
    for suffix in suffixes {
      let candidate = join_path_for(dir, resolved + suffix, platform)
      if is_executable_file(candidate) {
        return true
      }
    }
  }
  false
}

///|
async fn is_executable_file(path : String) -> Bool {
  let kind_ok = try (@fs.kind(path) is Regular) catch {
    _ => false
  }
  if !kind_ok {
    return false
  }
  @fs.can_execute(path) catch {
    _ => false
  }
}
