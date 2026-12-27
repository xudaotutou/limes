///|
/// Test support for console/launcher: a fake container runtime and fake kubectl
/// (shell scripts recording argv/environment), temp homes, and invocation parsing.
/// Unix-only tests gate themselves with #cfg; these helpers are portable.

///|
#cfg(not(platform="windows"))
let test_key : String = "sk-launcher-test-do-not-leak-4f2b"

///|
#derive(Eq, Debug)
pub(all) struct Invocation {
  mut number : Int32
  mut args : Array[String]
  mut key_in_env : Bool
  mut forbidden_in_env : Bool
}

///|
/// True when the invocation's first argument is 'subcommand'.
pub fn is_subcommand(invocation : Invocation, subcommand : String) -> Bool {
  invocation.args.length() > 0 && invocation.args[0] == subcommand
}

///|
/// True when one argument anywhere is 'subcommand' (kubectl prefixes --namespace).
pub fn has_subcommand(invocation : Invocation, subcommand : String) -> Bool {
  for arg in invocation.args {
    if arg == subcommand {
      return true
    }
  }
  false
}

///|
pub fn has_arg(invocation : Invocation, arg : String) -> Bool {
  for value in invocation.args {
    if value == arg {
      return true
    }
  }
  false
}

///|
/// The argument after the first occurrence of 'flag', if any.
pub fn arg_after(invocation : Invocation, flag : String) -> String? {
  let mut index = 0
  while index + 1 < invocation.args.length() {
    if invocation.args[index] == flag {
      return Some(invocation.args[index + 1])
    }
    index += 1
  }
  None
}

///|
#derive(Eq, Debug)
pub(all) struct FakeRuntime {
  root : String
  command : String
  state : String
  log : String
}

///|
async fn temp_root(prefix : String) -> String {
  let root = @fs.tmpdir(prefix~)
  let _ = try {
    @fs.mkdir(root, recursive=true, allow_existing=true)
    true
  } catch {
    _ => false
  }
  root
}

///|
/// Git for Windows marks cloned pack files read-only; `@fs.remove` cannot delete them
/// natively. Clear the read-only attribute before fixture cleanup and before tests that
/// exercise product removal on a cloned seed. No-op on POSIX.
#cfg(platform="windows")
async fn clear_readonly(path : String) -> Unit {
  match
    run_program(
      "attrib",
      ["-R", "/S", "/D", join_path(path, "*")],
      filtered_env(),
      None,
      Some(10000),
    ) {
    Ok(_) => ()
    Err(_) => ()
  }
}

///|
#cfg(not(platform="windows"))
async fn clear_readonly(_path : String) -> Unit {
  @async.sleep(0)
}

///|
async fn cleanup(path : String) -> Unit {
  clear_readonly(path)
  @fs.remove(path, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// Build an absolute `file://` URL for a local repository fixture. Unix paths keep their
/// leading slash (`file:///tmp/...`); Windows drive paths use forward slashes and a triple
/// slash (`file:///C:/...`) so the product URL validator accepts them on both platforms.
fn file_url(path : String) -> String {
  let clean = strip_windows_extended_prefix(path)
  if host_platform() == "windows" {
    let forward = clean.replace_all(old="\\", new="/")
    let rest = if forward.has_prefix("/") {
      forward[1:].to_owned()
    } else {
      forward
    }
    "file:///" + rest
  } else if clean.has_prefix("/") {
    "file://" + clean
  } else {
    "file:///" + clean
  }
}

///|
#cfg(not(platform="windows"))
fn local_script() -> String {
  (
    #|#!/bin/sh
    #|root=$(dirname "$0")
    #|root=$(dirname "$root")
    #|state="$root/state"
    #|log="$root/invocations.log"
    #|mkdir -p "$state/containers" "$state/ids"
    #|{
    #|  printf 'INVOCATION\n'
    #|  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
    #|  if [ -n "${LIMES_API_KEY+x}" ]; then printf 'ENV key=present\n'; else printf 'ENV key=absent\n'; fi
    #|  if [ -n "${LIMES_CONSOLE_TOKEN+x}" ] || [ -n "${LIMES_PROVIDER_KEY_FILE+x}" ]; then printf 'ENV forbidden=present\n'; else printf 'ENV forbidden=absent\n'; fi
    #|  printf 'END\n'
    #|} >> "$log"
    #|sub="${1:-}"
    #|case "$sub" in
    #|  run)
    #|    name=""
    #|    app_label=""
    #|    sess_label=""
    #|    managed_label=""
    #|    prev=""
    #|    for a in "$@"; do
    #|      if [ "$prev" = "--name" ]; then name="$a"; fi
    #|      case "$a" in
    #|        app.kubernetes.io/name=*) app_label="${a#app.kubernetes.io/name=}" ;;
    #|        limes/session=*) sess_label="${a#limes/session=}" ;;
    #|        limes/managed-by=*) managed_label="${a#limes/managed-by=}" ;;
    #|      esac
    #|      prev="$a"
    #|    done
    #|    if [ -f "$state/fail-agent" ]; then
    #|      printf 'agent boom\n' >&2
    #|      exit 125
    #|    fi
    #|    case "$name" in
    #|      *-gateway)
    #|        if [ -f "$state/fail-gateway" ]; then
    #|          printf 'gateway boom\n' >&2
    #|          exit 125
    #|        fi ;;
    #|    esac
    #|    n=0
    #|    if [ -f "$state/next-id" ]; then n=$(cat "$state/next-id"); fi
    #|    n=$((n + 1))
    #|    printf '%s\n' "$n" > "$state/next-id"
    #|    id="id-$n"
    #|    printf '[{"Id":"%s","State":{"Running":true,"ExitCode":0},"Config":{"Labels":{"app.kubernetes.io/name":"%s","limes/session":"%s","limes/managed-by":"%s"}}}]' "$id" "$app_label" "$sess_label" "$managed_label" > "$state/containers/$name.json"
    #|    printf '%s' "$name" > "$state/ids/$id"
    #|    printf '%s\n' "$id"
    #|    exit 0 ;;
    #|  inspect)
    #|    name=""
    #|    for a in "$@"; do name="$a"; done
    #|    if [ -f "$state/inspect-fails" ]; then
    #|      printf 'inspect broke\n' >&2
    #|      exit 125
    #|    fi
    #|    if [ -f "$state/containers/$name.json" ]; then
    #|      cat "$state/containers/$name.json"
    #|      printf '\n'
    #|      exit 0
    #|    fi
    #|    printf 'Error: no such object: %s\n' "$name" >&2
    #|    exit 125 ;;
    #|  rm)
    #|    if [ -f "$state/rm-fails" ]; then
    #|      printf 'rm broke\n' >&2
    #|      exit 1
    #|    fi
    #|    for a in "$@"; do
    #|      if [ "$a" = "-f" ] || [ "$a" = "rm" ]; then continue; fi
    #|      rm -f "$state/containers/$a.json"
    #|      if [ -f "$state/ids/$a" ]; then
    #|        owner_name=$(cat "$state/ids/$a")
    #|        rm -f "$state/containers/$owner_name.json" "$state/ids/$a"
    #|      fi
    #|    done
    #|    exit 0 ;;
    #|  image)
    #|    if [ "${2:-}" = "inspect" ]; then
    #|      if [ -f "$state/image-missing" ]; then
    #|        printf 'Error: no such image\n' >&2
    #|        exit 125
    #|      fi
    #|      exit 0
    #|    fi
    #|    exit 0 ;;
    #|  pull)
    #|    if [ -f "$state/pull-fails" ]; then
    #|      printf 'pull denied\n' >&2
    #|      exit 1
    #|    fi
    #|    rm -f "$state/image-missing"
    #|    exit 0 ;;
    #|  version)
    #|    if [ -f "$state/sleep-version" ]; then sleep 30; fi
    #|    if [ -f "$state/version-fails" ]; then
    #|      printf 'version broke\n' >&2
    #|      exit 1
    #|    fi
    #|    printf 'fake-version 1.0\n'
    #|    exit 0 ;;
    #|  info)
    #|    if [ -f "$state/info-fails" ]; then
    #|      printf 'info broke\n' >&2
    #|      exit 1
    #|    fi
    #|    printf 'fake engine ready\n'
    #|    exit 0 ;;
    #|  engine)
    #|    if [ -f "$state/engine-status-fails" ]; then
    #|      printf 'engine status broke\n' >&2
    #|      exit 1
    #|    fi
    #|    printf 'engine running\n'
    #|    exit 0 ;;
    #|  *) exit 0 ;;
    #|esac
    #|
  )
}

///|
#cfg(not(platform="windows"))
fn k8s_script() -> String {
  (
    #|#!/bin/sh
    #|root=$(dirname "$0")
    #|root=$(dirname "$root")
    #|state="$root/state"
    #|log="$root/invocations.log"
    #|mkdir -p "$state"
    #|n=0
    #|if [ -f "$state/count" ]; then n=$(cat "$state/count"); fi
    #|n=$((n + 1))
    #|printf '%s\n' "$n" > "$state/count"
    #|{
    #|  printf 'INVOCATION %s\n' "$n"
    #|  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
    #|  if [ -n "${LIMES_API_KEY+x}" ]; then printf 'ENV key=present\n'; else printf 'ENV key=absent\n'; fi
    #|  if [ -n "${LIMES_CONSOLE_TOKEN+x}" ] || [ -n "${LIMES_PROVIDER_KEY_FILE+x}" ]; then printf 'ENV forbidden=present\n'; else printf 'ENV forbidden=absent\n'; fi
    #|  printf 'END\n'
    #|} >> "$log"
    #|cat > "$state/stdin.$n"
    #|sub=""
    #|for arg in "$@"; do
    #|  case "$arg" in create|get|delete) sub="$arg"; break ;; esac
    #|done
    #|case "$sub" in
    #|  create)
    #|    if [ -f "$state/create-fails" ]; then
    #|      printf 'error: error validating "STDIN": the Pod is invalid\n' >&2
    #|      exit 1
    #|    fi
    #|    printf 'pod/limes-created\n'
    #|    exit 0 ;;
    #|  get)
    #|    if [ -f "$state/get-fails" ]; then
    #|      printf 'Error from server (Forbidden): pods is forbidden\n' >&2
    #|      exit 1
    #|    fi
    #|    is_events=0
    #|    for arg in "$@"; do
    #|      case "$arg" in events) is_events=1 ;; esac
    #|    done
    #|    if [ "$is_events" = 1 ]; then
    #|      if [ -f "$state/events-fails" ]; then
    #|        printf 'Error from server (Forbidden): events is forbidden\n' >&2
    #|        exit 1
    #|      fi
    #|      if [ -f "$state/events.json" ]; then cat "$state/events.json"; exit 0; fi
    #|      printf '{"items":[]}\n'
    #|      exit 0
    #|    fi
    #|    if [ -f "$state/pod.json" ]; then cat "$state/pod.json"; exit 0; fi
    #|    printf 'Error from server (NotFound): pods "limes-x" not found\n' >&2
    #|    exit 1 ;;
    #|  delete)
    #|    if [ -f "$state/delete-fails" ]; then
    #|      printf 'Error from server (Forbidden): pods is forbidden\n' >&2
    #|      exit 1
    #|    fi
    #|    printf 'pod deleted\n'
    #|    exit 0 ;;
    #|  *) exit 0 ;;
    #|esac
    #|
  )
}

///|
#cfg(not(platform="windows"))
async fn install_fake(
  prefix : String,
  name : String,
  k8s : Bool,
) -> FakeRuntime {
  let root = temp_root(prefix)
  let bin = join_path(root, "bin")
  let state = join_path(root, "state")
  let _ = try {
    @fs.mkdir(bin, recursive=true, allow_existing=true)
    @fs.mkdir(state, recursive=true, allow_existing=true)
    @fs.mkdir(
      join_path(state, "containers"),
      recursive=true,
      allow_existing=true,
    )
    @fs.mkdir(join_path(state, "ids"), recursive=true, allow_existing=true)
    true
  } catch {
    _ => false
  }
  let command = join_path(bin, name)
  let script = if k8s { k8s_script() } else { local_script() }
  @fs.write_text(command, script)
  @fs.chmod(command, 0o755)
  FakeRuntime::{
    root,
    command,
    state,
    log: join_path(root, "invocations.log"),
  }
}

///|
#cfg(not(platform="windows"))
async fn install_local(prefix : String, name : String) -> FakeRuntime {
  install_fake(prefix, name, false)
}

///|
#cfg(not(platform="windows"))
async fn install_kubectl(prefix : String) -> FakeRuntime {
  install_fake(prefix, "kubectl", true)
}

///|
#cfg(not(platform="windows"))
async fn write_state(
  fake : FakeRuntime,
  name : String,
  content : String,
) -> Unit {
  let path = join_path(fake.state, name)
  @fs.write_text(path, content)
}

///|
#cfg(not(platform="windows"))
fn key_file(fake : FakeRuntime) -> String {
  join_path(fake.root, "provider.key")
}

///|
#cfg(not(platform="windows"))
async fn write_key(fake : FakeRuntime) -> String {
  @fs.write_text(key_file(fake), test_key + "\n")
  test_key
}

///|
#cfg(not(platform="windows"))
async fn new_home(fake : FakeRuntime, name : String) -> String {
  let home = join_path(fake.root, name)
  @fs.mkdir(home, recursive=true, allow_existing=true)
  home
}

///|
#cfg(not(platform="windows"))
fn local_settings(
  fake : FakeRuntime,
  profile : RuntimeProfile,
) -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Local
  settings.profile = profile
  settings.command = fake.command
  settings.image = "limes:test"
  settings.provider_key_file = Some(key_file(fake))
  settings.user = "1000:1000"
  settings.selinux = SelinuxMode::Off
  settings.pull = PullPolicy::IfMissing
  settings
}

///|

///|
/// A local launcher whose audit ledger is the default under its home, independent of any
/// LIMES_AUDIT_FILE in the test runner's environment.
#cfg(not(platform="windows"))
fn local_launcher(settings : LauncherSettings, home : String) -> LocalLauncher {
  LocalLauncher::new_with_audit_file(
    settings,
    home,
    join_path(join_path(home, "audit"), "usage.jsonl"),
  )
}

///|
#cfg(not(platform="windows"))
fn k8s_settings(fake : FakeRuntime) -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::K8s
  settings.command = fake.command
  settings.image = "limes:test"
  settings.provider_key_file = Some(key_file(fake))
  settings.kube_namespace = Some("limes")
  settings
}

///|
#cfg(not(platform="windows"))
async fn invocations(fake : FakeRuntime) -> Array[Invocation] {
  let text = @fs.read_text(fake.log) catch { _ => return [] }
  let result : Array[Invocation] = []
  let mut current : Invocation? = None
  for raw_line in text.split("\n") {
    let line = raw_line.to_owned()
    if line.has_prefix("INVOCATION") {
      let number = if line.has_prefix("INVOCATION ") {
        @string.parse_int(line[11:].to_owned()) catch {
          _ => 0
        }
      } else {
        0
      }
      current = Some(Invocation::{
        number,
        args: [],
        key_in_env: false,
        forbidden_in_env: false,
      })
    } else if line == "END" {
      match current {
        Some(invocation) => {
          result.push(invocation)
          current = None
        }
        None => ()
      }
    } else {
      match current {
        Some(invocation) =>
          if line.has_prefix("ARG ") {
            invocation.args.push(line[4:].to_owned())
          } else if line == "ENV key=present" {
            invocation.key_in_env = true
          } else if line == "ENV forbidden=present" {
            invocation.forbidden_in_env = true
          }
        None => ()
      }
    }
  }
  result
}

///|
#cfg(not(platform="windows"))
async fn runs(fake : FakeRuntime) -> Array[Invocation] {
  let all = invocations(fake)
  let result : Array[Invocation] = []
  for invocation in all {
    if is_subcommand(invocation, "run") {
      result.push(invocation)
    }
  }
  result
}

///|
#cfg(not(platform="windows"))
async fn calls_with(
  fake : FakeRuntime,
  subcommand : String,
) -> Array[Invocation] {
  let all = invocations(fake)
  let result : Array[Invocation] = []
  for invocation in all {
    if has_subcommand(invocation, subcommand) {
      result.push(invocation)
    }
  }
  result
}

///|
#cfg(not(platform="windows"))
async fn stdin_text(fake : FakeRuntime, number : Int32) -> String {
  let path = join_path(fake.state, "stdin.\{number}")
  @fs.read_text(path) catch {
    _ => ""
  }
}

///|
fn parse_json(text : String) -> Json raise {
  @json.parse(text) catch {
    _ => fail("test fixture is not valid JSON")
  }
}

///|
fn check(cond : Bool, message : String) -> Unit raise {
  if !cond {
    fail(message)
  }
}

///|
fn contains(haystack : String, needle : String) -> Bool {
  haystack.contains(needle)
}

///|
fn array_has(values : Array[String], needle : String) -> Bool {
  for value in values {
    if value == needle {
      return true
    }
  }
  false
}

// --- control DB test helpers ----------------------------------------------------------

///|
/// True when `<home>/console.db` exists. Never opens the DB, so a negative check does not
/// create it.
async fn control_db_exists(home : String) -> Bool {
  @fs.exists(join_path(home, @db.control_db_file)) catch {
    _ => false
  }
}

///|
/// Every `launches` row in append order (`[]` when the DB does not exist; never creates
/// the DB).
async fn db_launch_lines(home : String) -> Array[String] {
  if !control_db_exists(home) {
    return []
  }
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the control DB: " + error)
  }
  defer db.close()
  match db.launch_log_json() {
    Ok(lines) => lines
    Err(error) => fail("could not read the launch rows: " + error)
  }
}

///|
/// The session's `file_sessions` mode, if it has a row.
fn db_facts_mode(home : String, session : String) -> String? raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the control DB: " + error)
  }
  defer db.close()
  match db.file_facts_mode(session) {
    Ok(mode) => mode
    Err(error) => fail("could not read the file facts mode: " + error)
  }
}

///|
/// The session's `sources` rows in insertion order.
fn db_source_rows(
  home : String,
  session : String,
) -> Array[@db.SourceRow] raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the control DB: " + error)
  }
  defer db.close()
  match db.list_sources(session) {
    Ok(rows) => rows
    Err(error) => fail("could not read the source rows: " + error)
  }
}

///|
/// The session's `artifacts` rows in `created_at`, `id` order.
fn db_artifact_rows(
  home : String,
  session : String,
) -> Array[@db.ArtifactRow] raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the control DB: " + error)
  }
  defer db.close()
  match db.list_artifacts(session) {
    Ok(rows) => rows
    Err(error) => fail("could not read the artifact rows: " + error)
  }
}

///|
#cfg(not(platform="windows"))
async fn stat_mode(path : String) -> String? {
  match run_program("stat", ["-c", "%a", path], filtered_env(), None, None) {
    Ok(output) if output.exit_code == 0 => Some(output.stdout.trim().to_owned())
    _ => None
  }
}

///|
/// Assert a Unix mode string where the platform has POSIX modes; a no-op on Windows.
#cfg(not(platform="windows"))
async fn assert_stat_mode(path : String, expected : String) -> Unit {
  @debug.assert_eq(stat_mode(path), Some(expected))
}

///|
#cfg(platform="windows")
fn assert_stat_mode(path : String, expected : String) -> Unit {
  let _ = path
  let _ = expected
  ()
}
