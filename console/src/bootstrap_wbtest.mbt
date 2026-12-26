///|
/// Linux host-entry tests: the pure container argv/env/mount builders, socket and
/// identity resolution, `start` preflight, network/ownership/health/cleanup
/// orchestration and `down`, all with an injected runtime runner and health probe.
/// No container runtime, network or root is needed.

///|
fn env_map_of(entries : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in entries {
    map.set(pair.0, pair.1)
  }
  map
}

///|
fn arg_after(args : Array[String], flag : String) -> String? {
  for i in 0..<args.length() {
    if args[i] == flag && i + 1 < args.length() {
      return Some(args[i + 1])
    }
  }
  None
}

///|
fn arg_index(args : Array[String], value : String) -> Int32 {
  for i in 0..<args.length() {
    if args[i] == value {
      return i
    }
  }
  -1
}

///|
fn has_arg(args : Array[String], value : String) -> Bool {
  arg_index(args, value) >= 0
}

///|
fn mount_args(args : Array[String]) -> Array[String] {
  let mounts : Array[String] = []
  for i in 0..<(args.length() - 1) {
    if args[i] == "-v" {
      mounts.push(args[i + 1])
    }
  }
  mounts
}

///|
fn env_pairs_in_argv(args : Array[String]) -> Array[String] {
  let pairs : Array[String] = []
  for i in 0..<(args.length() - 1) {
    if args[i] == "-e" {
      pairs.push(args[i + 1])
    }
  }
  pairs
}

///|
fn run_spec(
  profile : @launcher.RuntimeProfile,
  user : String,
  group_add : Array[String],
  userns_keep_id : Bool,
  selinux : Bool,
  secrets_dir : String?,
) -> ConsoleRunSpec {
  let env = console_container_env(ConsoleEnvInput::{
    token: "console-token-abc",
    mcp_token: "mcp-token-xyz",
    profile,
    session_image: "limes:test",
    launcher_user: "1000:1000",
    selinux,
    host_home: "/host/state",
    toolhost_image: "limes-toolhost:dev",
    person_label: Some("alice"),
    api_base: None,
    api_style: None,
    host_bridge_url: None,
    host_bridge_token: None,
  })
  ConsoleRunSpec::{
    command: "/usr/bin/docker",
    name: "limes-console",
    image: "limes-console:dev",
    network: "limes-console-net",
    network_alias: "limes-console",
    port: 18991,
    user,
    group_add,
    userns_keep_id,
    selinux,
    home: "/host/state",
    config_dir: "/host/config",
    secrets_dir,
    socket: "/run/docker.sock",
    env,
  }
}

///|
test "bootstrap: container env is the contract list with socket launcher and lease" {
  let env = console_container_env(ConsoleEnvInput::{
    token: "tok-1",
    mcp_token: "mcp-1",
    profile: @launcher.RuntimeProfile::Docker,
    session_image: "limes:custom",
    launcher_user: "1000:1000",
    selinux: false,
    host_home: "/host/state",
    toolhost_image: "ghcr.io/xudaotutou/limes-toolhost:test",
    person_label: Some("alice"),
    api_base: Some("http://host.docker.internal:3425/v1"),
    api_style: Some("openai"),
    host_bridge_url: None,
    host_bridge_token: None,
  })
  let map = env_map_of(env)
  @debug.assert_eq(map.get("LIMES_HOME"), Some("/state"))
  @debug.assert_eq(map.get("LIMES_UI_DIST"), Some("/ui"))
  @debug.assert_eq(map.get("LIMES_CONSOLE_LISTEN"), Some("0.0.0.0:18991"))
  @debug.assert_eq(map.get("LIMES_CONSOLE_TOKEN"), Some("tok-1"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER"), Some("socket"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_PROFILE"), Some("docker"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_SOCKET"), Some("/run/runtime.sock"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_HOST_HOME"), Some("/host/state"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_IMAGE"), Some("limes:custom"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_NETWORK"), Some("limes-console-net"))
  @debug.assert_eq(
    map.get("LIMES_LAUNCHER_MCP_INTERNAL_URL"),
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(map.get("LIMES_MCP_INTERNAL_TOKEN"), Some("mcp-1"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_PROVIDER_LEASE"), Some("1"))
  @debug.assert_eq(
    map.get("LIMES_CONSOLE_SECRETS_DIR"),
    Some("/config/secrets"),
  )
  @debug.assert_eq(map.get("LIMES_CONSOLE_CONFIG_DIR"), Some("/config"))
  @debug.assert_eq(
    map.get("LIMES_TOOLHOST_IMAGE"),
    Some("ghcr.io/xudaotutou/limes-toolhost:test"),
  )
  @debug.assert_eq(map.get("LIMES_PERSON_LABEL"), Some("alice"))
  @debug.assert_eq(map.get("LIMES_PROVIDER_KEY_FILE"), None)
  @debug.assert_eq(
    map.get("LIMES_AUDIT_FILE"),
    Some("/state/audit/usage.jsonl"),
  )
  @debug.assert_eq(map.get("LIMES_LAUNCHER_USER"), Some("1000:1000"))
  @debug.assert_eq(map.get("LIMES_LAUNCHER_SELINUX"), Some("off"))
  @debug.assert_eq(
    map.get("LIMES_LAUNCHER_API_BASE"),
    Some("http://host.docker.internal:3425/v1"),
  )
  @debug.assert_eq(map.get("LIMES_LAUNCHER_API_STYLE"), Some("openai"))
  @debug.assert_eq(map.get("LIMES_MCP_CONFIG_FILE"), None)
  @debug.assert_eq(map.get("LIMES_MCP_SECRETS_DIR"), None)
  // Optional keys are absent when not configured.
  let minimal = env_map_of(
    console_container_env(ConsoleEnvInput::{
      token: "tok-2",
      mcp_token: "mcp-2",
      profile: @launcher.RuntimeProfile::Kiri,
      session_image: "limes:test",
      launcher_user: "0:0",
      selinux: true,
      host_home: "/s",
      toolhost_image: "limes-toolhost:dev",
      person_label: None,
      api_base: None,
      api_style: None,
      host_bridge_url: None,
      host_bridge_token: None,
    }),
  )
  @debug.assert_eq(minimal.get("LIMES_LAUNCHER_PROFILE"), Some("kiri"))
  @debug.assert_eq(minimal.get("LIMES_LAUNCHER_SELINUX"), Some("on"))
  @debug.assert_eq(minimal.get("LIMES_LAUNCHER_API_BASE"), None)
  @debug.assert_eq(minimal.get("LIMES_LAUNCHER_API_STYLE"), None)
  @debug.assert_eq(minimal.get("LIMES_MCP_CONFIG_FILE"), None)
  @debug.assert_eq(minimal.get("LIMES_MCP_SECRETS_DIR"), None)
  @debug.assert_eq(minimal.get("LIMES_PERSON_LABEL"), None)
  @debug.assert_eq(
    minimal.get("LIMES_TOOLHOST_IMAGE"),
    Some("limes-toolhost:dev"),
  )
  @debug.assert_eq(minimal.get("LIMES_PROVIDER_KEY_FILE"), None)
}

///|
test "bootstrap: run argv carries labels, network/alias, port, user, mounts and env" {
  let spec = run_spec(
    @launcher.RuntimeProfile::Docker,
    "0:0",
    [],
    false,
    false,
    Some("/host/config/secrets"),
  )
  let args = console_run_argv(spec)
  @debug.assert_eq(args[0], "run")
  @debug.assert_eq(args[1], "-d")
  @debug.assert_eq(arg_after(args, "--name"), Some("limes-console"))
  // Labels: all three ownership labels.
  let labels : Array[String] = []
  for i in 0..<(args.length() - 1) {
    if args[i] == "--label" {
      labels.push(args[i + 1])
    }
  }
  @debug.assert_eq(labels.length(), 3)
  check(labels.contains("app.kubernetes.io/name=limes"), labels.join(" "))
  check(labels.contains("limes/console-role=console"), labels.join(" "))
  check(
    labels.contains("limes/console-managed-by=limes-console"),
    labels.join(" "),
  )
  @debug.assert_eq(arg_after(args, "--network"), Some("limes-console-net"))
  @debug.assert_eq(arg_after(args, "--network-alias"), Some("limes-console"))
  @debug.assert_eq(arg_after(args, "-p"), Some("127.0.0.1:18991:18991"))
  @debug.assert_eq(arg_after(args, "--user"), Some("0:0"))
  check(!has_arg(args, "--group-add"), "root must not get --group-add")
  check(!has_arg(args, "--userns=keep-id"), "docker must not get keep-id")
  let mounts = mount_args(args)
  @debug.assert_eq(mounts.length(), 4)
  check(mounts.contains("/host/state:/state"), mounts.join(" "))
  check(mounts.contains("/host/config:/config:ro"), mounts.join(" "))
  check(
    mounts.contains("/host/config/secrets:/config/secrets"),
    mounts.join(" "),
  )
  check(
    mounts.contains("/run/docker.sock:/run/runtime.sock:ro"),
    mounts.join(" "),
  )
  // The rw secrets mount comes after the ro /config mount so it is not shadowed.
  let config_index = arg_index(args, "/host/config:/config:ro")
  let secrets_index = arg_index(args, "/host/config/secrets:/config/secrets")
  check(secrets_index > config_index, "secrets mount after config mount")
  // Environment in argv: non-secret values inline; the two tokens by name only.
  let env_args = env_pairs_in_argv(args)
  check(
    env_args.contains("LIMES_LAUNCHER=socket"),
    "launcher env in argv: " + env_args.join(" "),
  )
  check(env_args.contains("LIMES_LAUNCHER_PROFILE=docker"), env_args.join(" "))
  check(
    env_args.contains("LIMES_CONSOLE_SECRETS_DIR=/config/secrets"),
    env_args.join(" "),
  )
  check(env_args.contains("LIMES_PERSON_LABEL=alice"), env_args.join(" "))
  check(
    env_args.contains("LIMES_LAUNCHER_PROVIDER_LEASE=1"),
    env_args.join(" "),
  )
  check(
    !env_args.contains("LIMES_PROVIDER_KEY_FILE"),
    "no provider key file in argv: " + env_args.join(" "),
  )
  check(env_args.contains("LIMES_CONSOLE_TOKEN"), "token forwarded by name")
  check(
    !env_args.contains("LIMES_CONSOLE_TOKEN=console-token-abc"),
    "console token must never be in argv",
  )
  check(env_args.contains("LIMES_MCP_INTERNAL_TOKEN"), "MCP token by name")
  check(
    !env_args.contains("LIMES_MCP_INTERNAL_TOKEN=mcp-token-xyz"),
    "MCP token must never be in argv",
  )
  for arg in args {
    check(
      !arg.contains("console-token-abc") && !arg.contains("mcp-token-xyz"),
      "no token may appear in any argv element: " + arg,
    )
  }
  // The image is the last argument.
  @debug.assert_eq(args[args.length() - 1], "limes-console:dev")
  // The forwarded tokens live in the run child's environment.
  let run_env = console_run_process_env(spec)
  @debug.assert_eq(
    run_env.get("LIMES_CONSOLE_TOKEN"),
    Some("console-token-abc"),
  )
  @debug.assert_eq(
    run_env.get("LIMES_MCP_INTERNAL_TOKEN"),
    Some("mcp-token-xyz"),
  )
}

///|
fn group_add_args(args : Array[String]) -> Array[String] {
  let groups : Array[String] = []
  for i in 0..<(args.length() - 1) {
    if args[i] == "--group-add" {
      groups.push(args[i + 1])
    }
  }
  groups
}

///|
test "bootstrap: non-root docker gets the socket group; kiri also gets group 0; rootless podman gets keep-id" {
  let docker_spec = run_spec(
    @launcher.RuntimeProfile::Docker,
    "1001:1002",
    ["998"],
    false,
    false,
    None,
  )
  let docker_args = console_run_argv(docker_spec)
  @debug.assert_eq(arg_after(docker_args, "--user"), Some("1001:1002"))
  @debug.assert_eq(group_add_args(docker_args), ["998"])
  check(!has_arg(docker_args, "--userns=keep-id"), "docker no keep-id")
  @debug.assert_eq(mount_args(docker_args).length(), 3)

  // Kiri's bind-mounted socket appears root:root 0660, so the non-root console needs both
  // the host socket group and group 0.
  let kiri_spec = run_spec(
    @launcher.RuntimeProfile::Kiri,
    "1001:1002",
    ["998", "0"],
    false,
    false,
    None,
  )
  let kiri_args = console_run_argv(kiri_spec)
  @debug.assert_eq(group_add_args(kiri_args), ["998", "0"])
  check(!has_arg(kiri_args, "--userns=keep-id"), "kiri no keep-id")
  // A socket group of 0 collapses to one --group-add 0.
  @debug.assert_eq(
    console_supplementary_groups(@launcher.RuntimeProfile::Kiri, "0"),
    ["0"],
  )
  @debug.assert_eq(
    console_supplementary_groups(@launcher.RuntimeProfile::Docker, "998"),
    ["998"],
  )

  // Rootless Podman maps the user with keep-id and adds no supplementary groups.
  let podman_spec = run_spec(
    @launcher.RuntimeProfile::Podman,
    "1001:1002",
    [],
    true,
    true,
    None,
  )
  let podman_args = console_run_argv(podman_spec)
  check(has_arg(podman_args, "--userns=keep-id"), "rootless podman keep-id")
  check(!has_arg(podman_args, "--group-add"), "podman no group-add")
  // SELinux :z goes on state/config mounts, not the socket.
  let mounts = mount_args(podman_args)
  check(mounts.contains("/host/state:/state:z"), mounts.join(" "))
  check(mounts.contains("/host/config:/config:ro,z"), mounts.join(" "))
  check(
    mounts.contains("/run/docker.sock:/run/runtime.sock:ro"),
    mounts.join(" "),
  )
  // :z also applies to the secrets mount (rw), never to the socket.
  let secrets_spec = run_spec(
    @launcher.RuntimeProfile::Podman,
    "1001:1002",
    [],
    true,
    true,
    Some("/host/config/secrets"),
  )
  let secrets_mounts = mount_args(console_run_argv(secrets_spec))
  check(
    secrets_mounts.contains("/host/config/secrets:/config/secrets:z"),
    secrets_mounts.join(" "),
  )
  check(
    secrets_mounts.contains("/run/docker.sock:/run/runtime.sock:ro"),
    secrets_mounts.join(" "),
  )
  // Rootful Podman (root bootstrap) never emits keep-id.
  let rootful_spec = run_spec(
    @launcher.RuntimeProfile::Podman,
    "0:0",
    [],
    false,
    false,
    None,
  )
  check(
    !has_arg(console_run_argv(rootful_spec), "--userns=keep-id"),
    "rootful podman no keep-id",
  )
}

///|
test "bootstrap: ownership labels and health body parsing" {
  @debug.assert_eq(
    console_labels_owned(env_map_of(console_container_labels())),
    true,
  )
  // A launcher-owned console (limes-launcher) is foreign to this host entry.
  let launcher_owned = env_map_of([
    ("app.kubernetes.io/name", "limes"),
    ("limes/console-role", "console"),
    ("limes/console-managed-by", "limes-launcher"),
  ])
  @debug.assert_eq(console_labels_owned(launcher_owned), false)
  @debug.assert_eq(console_labels_owned(Map([])), false)
  @debug.assert_eq(health_body_ok("{\"ok\":true}"), true)
  @debug.assert_eq(health_body_ok("{\"ok\":false}"), false)
  @debug.assert_eq(health_body_ok("not json"), false)
  @debug.assert_eq(health_body_ok(""), false)
}

///|
test "bootstrap: success lines print URL and the token exactly once" {
  let lines = start_success_lines(18999, "abc123", false)
  @debug.assert_eq(lines[0], "URL: http://127.0.0.1:18999/")
  @debug.assert_eq(lines[1], "Token: abc123")
  let joined = lines.join("\n")
  @debug.assert_eq(joined.split("abc123").to_array().length(), 2)
  check(joined.contains("Ctrl-C"), joined)
  let detached = start_success_lines(18999, "abc123", true).join("\n")
  check(detached.contains("limes-console down"), detached)
  check(!detached.contains("Ctrl-C"), detached)
}

///|
async test "bootstrap: identity detection parses id -u/id -g and rejects bad output" {
  let calls : Array[String] = []
  let root_runner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    if args[0] == "-u" {
      Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "0\n", stderr: "", })
    } else {
      Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "0\n", stderr: "", })
    }
  }
  let root = match detect_console_identity(root_runner) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      ConsoleIdentity::nonroot_default()
    }
  }
  @debug.assert_eq(root.is_root(), true)
  @debug.assert_eq(root.uid_gid(), "0:0")
  @debug.assert_eq(calls, ["id -u", "id -g"])

  let user_runner = async fn(
    _program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    if args[0] == "-u" {
      Ok(@launcher.CommandOutput::{
        exit_code: 0,
        stdout: "1001\n",
        stderr: "",
      })
    } else {
      Ok(@launcher.CommandOutput::{
        exit_code: 0,
        stdout: "1002\n",
        stderr: "",
      })
    }
  }
  let user = match detect_console_identity(user_runner) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      ConsoleIdentity::nonroot_default()
    }
  }
  @debug.assert_eq(user.uid, "1001")
  @debug.assert_eq(user.gid, "1002")
  @debug.assert_eq(user.is_root(), false)
  @debug.assert_eq(user.uid_gid(), "1001:1002")

  let bad_runner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Ok(@launcher.CommandOutput::{ exit_code: 1, stdout: "", stderr: "no id\n", })
  }
  match detect_console_identity(bad_runner) {
    Ok(_) => fail("a failing id must fail identity detection")
    Err(error) => check(error.contains("id -u"), error)
  }
}

///|
async test "bootstrap: read_socket_gid parses stat -c %g and errors clearly" {
  let calls : Array[String] = []
  let runner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "998\n", stderr: "", })
  }
  let gid = match read_socket_gid("/run/docker.sock", runner) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      ""
    }
  }
  @debug.assert_eq(gid, "998")
  @debug.assert_eq(calls, ["stat -c %g /run/docker.sock"])
  let bad = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Ok(@launcher.CommandOutput::{
      exit_code: 1,
      stdout: "",
      stderr: "denied\n",
    })
  }
  match read_socket_gid("/run/docker.sock", bad) {
    Ok(_) => fail("a failing stat must fail socket gid detection")
    Err(error) => {
      check(error.contains("stat -c %g"), error)
      check(error.contains("group"), error)
    }
  }
}

///|
async test "bootstrap: socket resolution precedence and podman/kiri defaults" {
  let get_none = fn(_name : String) -> String? { None }
  let get_xdg = fn(name : String) -> String? {
    if name == "XDG_RUNTIME_DIR" {
      Some("/run/user/1001")
    } else {
      None
    }
  }
  let get_env = fn(name : String) -> String? {
    if name == "LIMES_CONSOLE_SOCKET" {
      Some("/custom/runtime.sock")
    } else {
      None
    }
  }
  // Docker default.
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Docker,
      None,
      get_none,
      "/work",
      false,
      "linux",
    ),
    Ok("/var/run/docker.sock"),
  )
  // Podman rootless uses XDG_RUNTIME_DIR when set.
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Podman,
      None,
      get_xdg,
      "/work",
      false,
      "linux",
    ),
    Ok("/run/user/1001/podman/podman.sock"),
  )
  // Podman rootless without XDG_RUNTIME_DIR, and rootful, use /run/podman/podman.sock.
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Podman,
      None,
      get_none,
      "/work",
      false,
      "linux",
    ),
    Ok("/run/podman/podman.sock"),
  )
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Podman,
      None,
      get_xdg,
      "/work",
      true,
      "linux",
    ),
    Ok("/run/podman/podman.sock"),
  )
  // Kiri has no default: a clear error naming --socket / LIMES_CONSOLE_SOCKET.
  match
    resolve_container_socket(
      @launcher.RuntimeProfile::Kiri,
      None,
      get_none,
      "/work",
      false,
      "linux",
    ) {
    Ok(_) => fail("kiri without a socket must fail")
    Err(error) => {
      check(error.contains("--socket"), error)
      check(error.contains("LIMES_CONSOLE_SOCKET"), error)
      check(error.contains("docker/podman"), error)
      check(error.contains("limes-launcher"), error)
    }
  }
  // LIMES_CONSOLE_SOCKET applies to every profile; --socket wins over it.
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Kiri,
      None,
      get_env,
      "/work",
      false,
      "linux",
    ),
    Ok("/custom/runtime.sock"),
  )
  @debug.assert_eq(
    resolve_container_socket(
      @launcher.RuntimeProfile::Docker,
      Some("/explicit.sock"),
      get_env,
      "/work",
      false,
      "linux",
    ),
    Ok("/explicit.sock"),
  )
}

///|
/// A configurable fake runtime for `start`/`down` orchestration. `calls` records
/// `program + " " + argv.join(" ")`; `envs` records the child environment per call. No
/// real process runs.
#cfg(not(platform="windows"))
struct FakeRuntimeState {
  mut existing : String?
  mut started : Bool
  mut post_running : Bool
  mut post_exit : Int32
  mut logs_body : String
  mut network_exists : Bool
  /// The JSON `network inspect` returns when `network_exists` is true. Empty means the
  /// network carries the expected `limes/console-network=limes-launcher` label.
  mut network_inspect_body : String
}

///|
#cfg(not(platform="windows"))
fn FakeRuntimeState::new() -> FakeRuntimeState {
  {
    existing: None,
    started: false,
    post_running: true,
    post_exit: 0,
    logs_body: "",
    network_exists: false,
    network_inspect_body: "",
  }
}

///|
/// A `network inspect` JSON body (Docker shape: an array with one network object) with
/// the given labels; `None` means a network object with no `Labels` field.
#cfg(not(platform="windows"))
fn network_inspect_body(labels : Map[String, String]?) -> String {
  let object : Map[String, @json.Json] = {
    "Name": @json.Json::string("limes-console-net"),
  }
  match labels {
    Some(map) => {
      let json_labels : Map[String, @json.Json] = Map([])
      for key, value in map {
        json_labels.set(key, @json.Json::string(value))
      }
      object["Labels"] = @json.Json::object(json_labels)
    }
    None => ()
  }
  @json.Json::array([@json.Json::object(object)]).stringify()
}

///|
#cfg(not(platform="windows"))
fn owned_network_labels() -> Map[String, String] {
  Map([("limes/console-network", "limes-launcher")])
}

///|
#cfg(not(platform="windows"))
fn fake_runtime(
  state : FakeRuntimeState,
  calls : Array[String],
  envs : Array[Map[String, String]],
) -> ProgramRunner {
  async fn(
    program : String,
    args : Array[String],
    env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    envs.push(env)
    let command = if args.length() > 0 { args[0] } else { "" }
    let sub = if args.length() > 1 { args[1] } else { "" }
    match command {
      "inspect" =>
        if state.started {
          if state.post_running {
            Ok(@launcher.CommandOutput::{
              exit_code: 0,
              stdout: owned_inspect_body(true, 0),
              stderr: "",
            })
          } else {
            Ok(@launcher.CommandOutput::{
              exit_code: 0,
              stdout: owned_inspect_body(false, state.post_exit),
              stderr: "",
            })
          }
        } else {
          match state.existing {
            Some(body) =>
              Ok(@launcher.CommandOutput::{
                exit_code: 0,
                stdout: body,
                stderr: "",
              })
            None =>
              Ok(@launcher.CommandOutput::{
                exit_code: 1,
                stdout: "",
                stderr: "Error: No such container: limes-console\n",
              })
          }
        }
      "network" =>
        if sub == "inspect" {
          if state.network_exists {
            let body = if state.network_inspect_body.length() > 0 {
              state.network_inspect_body
            } else {
              network_inspect_body(Some(owned_network_labels()))
            }
            Ok(@launcher.CommandOutput::{
              exit_code: 0,
              stdout: body,
              stderr: "",
            })
          } else {
            Ok(@launcher.CommandOutput::{
              exit_code: 1,
              stdout: "",
              stderr: "Error: No such network: limes-console-net\n",
            })
          }
        } else {
          state.network_exists = true
          Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "", stderr: "", })
        }
      "run" => {
        state.started = true
        Ok(@launcher.CommandOutput::{
          exit_code: 0,
          stdout: "container-id\n",
          stderr: "",
        })
      }
      "logs" =>
        Ok(@launcher.CommandOutput::{
          exit_code: 0,
          stdout: state.logs_body,
          stderr: "",
        })
      _ =>
        Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "", stderr: "", })
    }
  }
}

///|
#cfg(not(platform="windows"))
fn call_index_of(calls : Array[String], needle : String) -> Int32 {
  for i in 0..<calls.length() {
    if calls[i].contains(needle) {
      return i
    }
  }
  -1
}

///|
#cfg(not(platform="windows"))
async fn prepared_docker(
  root : String,
  identity : ConsoleIdentity,
  extra_env : Array[(String, String)],
  host_selinux~ : Bool = false,
) -> StartPrepared {
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  for pair in extra_env {
    env.set(pair.0, pair.1)
  }
  match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity~,
      host_selinux~,
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
}

///|
#cfg(not(platform="windows"))
async test "start preflight: old config derives the socket, preflights images, mints fresh tokens and never saves them" {
  let root = @fs.tmpdir(prefix="limes-cli-start-preflight-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  // An old v1 config.json has no socket field: start derives it from LIMES_CONSOLE_SOCKET.
  let env = write_start_fixture(root, @launcher.RuntimeProfile::Docker, None)
  let expected_command = fake_command(root, "docker")
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared.socket, resolved_console_socket(root))
  @debug.assert_eq(prepared.config.command, expected_command)
  @debug.assert_eq(prepared.config.runtime, @launcher.RuntimeProfile::Docker)
  @debug.assert_eq(prepared.config.image, "limes:test")
  @debug.assert_eq(prepared.config.console_image, "limes-console:dev")
  @debug.assert_eq(prepared.token.length(), 64)
  @debug.assert_eq(prepared.mcp_token.length(), 64)
  check(prepared.token != prepared.mcp_token, "the two tokens are distinct")
  let real_root = @fs.realpath(root) catch { _ => root }
  let expected_home = @launcher.join_path(real_root, "home")
  @debug.assert_eq(prepared.home, expected_home)
  @debug.assert_eq(prepared.run_spec.home, expected_home)
  @debug.assert_eq(prepared.run_spec.config_dir, config_dir(root))
  @debug.assert_eq(prepared.run_spec.socket, resolved_console_socket(root))
  // Root bootstrap: console user 0:0, sessions default LIMES_LAUNCHER_USER 1000:1000.
  @debug.assert_eq(prepared.run_spec.user, "0:0")
  @debug.assert_eq(prepared.run_spec.group_add, [])
  @debug.assert_eq(prepared.run_spec.userns_keep_id, false)
  let env_map = env_map_of(prepared.env)
  @debug.assert_eq(env_map.get("LIMES_HOME"), Some("/state"))
  @debug.assert_eq(env_map.get("LIMES_CONSOLE_TOKEN"), Some(prepared.token))
  @debug.assert_eq(
    env_map.get("LIMES_MCP_INTERNAL_TOKEN"),
    Some(prepared.mcp_token),
  )
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER"), Some("socket"))
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_PROFILE"), Some("docker"))
  @debug.assert_eq(
    env_map.get("LIMES_LAUNCHER_SOCKET"),
    Some("/run/runtime.sock"),
  )
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_HOST_HOME"), Some(expected_home))
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_IMAGE"), Some("limes:test"))
  @debug.assert_eq(
    env_map.get("LIMES_LAUNCHER_NETWORK"),
    Some("limes-console-net"),
  )
  @debug.assert_eq(
    env_map.get("LIMES_LAUNCHER_MCP_INTERNAL_URL"),
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(env_map.get("LIMES_PROVIDER_KEY_FILE"), None)
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_PROVIDER_LEASE"), Some("1"))
  @debug.assert_eq(
    env_map.get("LIMES_CONSOLE_SECRETS_DIR"),
    Some("/config/secrets"),
  )
  @debug.assert_eq(env_map.get("LIMES_CONSOLE_CONFIG_DIR"), Some("/config"))
  @debug.assert_eq(
    env_map.get("LIMES_TOOLHOST_IMAGE"),
    Some("limes-toolhost:dev"),
  )
  @debug.assert_eq(env_map.get("LIMES_PERSON_LABEL"), None)
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_USER"), Some("1000:1000"))
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_SELINUX"), Some("off"))
  // Fresh tokens per start; no token or key value is written into the config dir.
  let second = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  check(
    prepared.token != second.token,
    "each start mints a fresh console token",
  )
  check(
    prepared.mcp_token != second.mcp_token,
    "each start mints a fresh MCP token",
  )
  for name in @fs.readdir(config_dir(root), sort=true) {
    let content = read_text_or_empty(
      @launcher.join_path(config_dir(root), name),
    )
    check(!content.contains(prepared.token), "no file holds the console token")
    check(!content.contains(prepared.mcp_token), "no file holds the MCP token")
  }
  // The fake runtime log shows both images were inspected and nothing was pulled.
  let log = fake_log(root, "docker")
  check(log.contains("image inspect limes:test"), log)
  check(log.contains("image inspect limes-console:dev"), log)
  check(!log.contains("pull"), "start never pulls images")
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: missing socket, missing images and unready runtime are clear errors" {
  // Missing socket: an old config (no stored socket) on Docker derives the socket
  // from LIMES_CONSOLE_SOCKET. Point that at a path that cannot exist, so the test
  // does not depend on whether the CI host happens to have /var/run/docker.sock.
  let root = @fs.tmpdir(prefix="limes-cli-start-nosock-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let missing_socket = @launcher.join_path(root, "run/missing.sock")
  let env = write_start_fixture(root, @launcher.RuntimeProfile::Docker, None)
  let env_no_socket = env_without(env, ["LIMES_CONSOLE_SOCKET"])
  env_no_socket.set("LIMES_CONSOLE_SOCKET", missing_socket)
  match
    prepare_start_with(
      start_options(root),
      env_get(env_no_socket),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start without a socket must fail")
    Err(error) => {
      check(error.contains("runtime socket"), error)
      check(error.contains(missing_socket), error)
      check(error.contains("does not exist"), error)
      check(error.contains("setup --socket"), error)
    }
  }
  check(
    fake_log(root, "docker").length() == 0,
    "socket check happens before probing",
  )
  @fs.remove(root, recursive=true, allow_missing=true)

  // A directory at the socket path is refused as not a Unix socket.
  let dir_root = @fs.tmpdir(prefix="limes-cli-start-dirsock-")
  install_fake(dir_root, "docker")
  fake_mark(dir_root, "docker", "has-image")
  let dir_socket = @launcher.join_path(dir_root, "run/runtime.sock")
  @fs.mkdir(dir_socket, recursive=true, allow_existing=true)
  let _ = write_start_fixture(
    dir_root,
    @launcher.RuntimeProfile::Docker,
    Some(dir_socket),
  )
  match
    prepare_start_with(
      start_options(dir_root),
      env_get(runtime_env(dir_root, [])),
      dir_root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("a directory at the socket path must be refused")
    Err(error) => {
      check(error.contains("is a directory"), error)
      check(error.contains("not a Unix socket"), error)
    }
  }
  check(
    fake_log(dir_root, "docker").length() == 0,
    "the socket kind is checked before probing",
  )
  @fs.remove(dir_root, recursive=true, allow_missing=true)

  // Kiri with no socket is a clear error even with a config.
  let kiri_root = @fs.tmpdir(prefix="limes-cli-start-kirisock-")
  install_fake(kiri_root, "kiri")
  fake_mark(kiri_root, "kiri", "has-image")
  let kiri_env = write_start_fixture(
    kiri_root,
    @launcher.RuntimeProfile::Kiri,
    None,
  )
  let kiri_env = env_without(kiri_env, ["LIMES_CONSOLE_SOCKET"])
  match
    prepare_start_with(
      start_options(kiri_root),
      env_get(kiri_env),
      kiri_root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("kiri without a socket must fail")
    Err(error) => {
      check(
        error.contains("Kiri on Linux needs a Docker-compatible socket"),
        error,
      )
      check(error.contains("--socket"), error)
      check(error.contains("LIMES_CONSOLE_SOCKET"), error)
    }
  }
  check(
    fake_log(kiri_root, "kiri").length() == 0,
    "kiri socket resolution happens before probing",
  )
  @fs.remove(kiri_root, recursive=true, allow_missing=true)

  // Session image missing.
  let img_root = @fs.tmpdir(prefix="limes-cli-start-noimg-")
  install_fake(img_root, "docker")
  fake_mark_image(img_root, "docker", "limes-console:dev") catch {
    _ => ()
  }
  let _ = create_socket_placeholder(img_root)
  let img_env = write_start_fixture(
    img_root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(img_root)),
  )
  match
    prepare_start_with(
      start_options(img_root),
      env_get(img_env),
      img_root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start must fail when the session image is missing")
    Err(error) => {
      check(error.contains("session image"), error)
      check(error.contains("limes:test"), error)
      check(error.contains("just image"), error)
      check(error.contains("does not fall back"), error)
      check(error.contains("does not pull"), error)
    }
  }
  check(!fake_log(img_root, "docker").contains("pull"), "start never pulls")
  @fs.remove(img_root, recursive=true, allow_missing=true)

  // Console image missing.
  let cons_root = @fs.tmpdir(prefix="limes-cli-start-nocons-")
  install_fake(cons_root, "docker")
  fake_mark_image(cons_root, "docker", "limes:test") catch {
    _ => ()
  }
  let _ = create_socket_placeholder(cons_root)
  let cons_env = write_start_fixture(
    cons_root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(cons_root)),
  )
  match
    prepare_start_with(
      start_options(cons_root),
      env_get(cons_env),
      cons_root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start must fail when the console image is missing")
    Err(error) => {
      check(error.contains("console image"), error)
      check(error.contains("limes-console:dev"), error)
      check(error.contains("just console-image"), error)
      check(error.contains("does not fall back"), error)
    }
  }
  @fs.remove(cons_root, recursive=true, allow_missing=true)

  // Runtime engine not ready.
  let down_root = @fs.tmpdir(prefix="limes-cli-start-down-")
  install_fake(down_root, "docker")
  fake_mark(down_root, "docker", "has-image")
  fake_mark(down_root, "docker", "not-ready")
  let _ = create_socket_placeholder(down_root)
  let down_env = write_start_fixture(
    down_root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(down_root)),
  )
  match
    prepare_start_with(
      start_options(down_root),
      env_get(down_env),
      down_root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("start must fail when the runtime is not ready")
    Err(error) => {
      check(error.contains("runtime preflight failed"), error)
      check(error.contains("does not fall back"), error)
      check(error.contains("engine is not running"), error)
    }
  }
  @fs.remove(down_root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: non-root docker user, socket group and LIMES_LAUNCHER_USER" {
  let root = @fs.tmpdir(prefix="limes-cli-start-nonroot-")
  let identity = ConsoleIdentity::{
    uid: "1001",
    gid: "1002",
    socket_gid: Some("998"),
  }
  let prepared = prepared_docker(root, identity, [])
  @debug.assert_eq(prepared.run_spec.user, "1001:1002")
  @debug.assert_eq(prepared.run_spec.group_add, ["998"])
  let env_map = env_map_of(prepared.env)
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_USER"), Some("1001:1002"))
  let args = console_run_argv(prepared.run_spec)
  @debug.assert_eq(arg_after(args, "--user"), Some("1001:1002"))
  @debug.assert_eq(arg_after(args, "--group-add"), Some("998"))
  @fs.remove(root, recursive=true, allow_missing=true)

  // The operator's LIMES_LAUNCHER_USER applies to sessions, not to the console user.
  let root2 = @fs.tmpdir(prefix="limes-cli-start-launcheruser-")
  let prepared2 = prepared_docker(root2, identity, [
    ("LIMES_LAUNCHER_USER", "0:0"),
  ])
  @debug.assert_eq(prepared2.run_spec.user, "1001:1002")
  @debug.assert_eq(
    env_map_of(prepared2.env).get("LIMES_LAUNCHER_USER"),
    Some("0:0"),
  )
  @fs.remove(root2, recursive=true, allow_missing=true)

  // Root bootstrap: LIMES_LAUNCHER_USER default is 1000:1000, but an explicit value wins.
  let root3 = @fs.tmpdir(prefix="limes-cli-start-rootuser-")
  let prepared3 = prepared_docker(root3, ConsoleIdentity::root(), [
    ("LIMES_LAUNCHER_USER", "0:0"),
  ])
  @debug.assert_eq(prepared3.run_spec.user, "0:0")
  @debug.assert_eq(
    env_map_of(prepared3.env).get("LIMES_LAUNCHER_USER"),
    Some("0:0"),
  )
  @fs.remove(root3, recursive=true, allow_missing=true)

  // Invalid LIMES_LAUNCHER_USER is refused before any container runs.
  let root4 = @fs.tmpdir(prefix="limes-cli-start-baduser-")
  install_fake(root4, "docker")
  fake_mark(root4, "docker", "has-image")
  let _ = create_socket_placeholder(root4)
  let env4 = write_start_fixture(
    root4,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root4)),
  )
  env4.set("LIMES_LAUNCHER_USER", "1000 1000")
  match
    prepare_start_with(
      start_options(root4),
      env_get(env4),
      root4,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("a bad LIMES_LAUNCHER_USER must be refused")
    Err(error) => {
      check(error.contains("LIMES_LAUNCHER_USER"), error)
      check(error.contains("spaces"), error)
    }
  }
  @fs.remove(root4, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: socket gid is read with stat when non-root docker has none" {
  let root = @fs.tmpdir(prefix="limes-cli-start-stat-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  let calls : Array[String] = []
  let stat_runner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "777\n", stderr: "", })
  }
  let identity = ConsoleIdentity::{
    uid: "1001",
    gid: "1002",
    socket_gid: None,
  }
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      stat_runner,
      identity~,
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared.run_spec.group_add, ["777"])
  @debug.assert_eq(calls.length(), 1)
  check(calls[0].contains("stat -c %g"), calls[0])
  @fs.remove(root, recursive=true, allow_missing=true)

  // A failing stat is a clear error, not a silent skip.
  let root2 = @fs.tmpdir(prefix="limes-cli-start-statfail-")
  install_fake(root2, "docker")
  fake_mark(root2, "docker", "has-image")
  let _ = create_socket_placeholder(root2)
  let env2 = write_start_fixture(
    root2,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root2)),
  )
  let bad_stat = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Ok(@launcher.CommandOutput::{ exit_code: 1, stdout: "", stderr: "nope\n", })
  }
  match
    prepare_start_with(
      start_options(root2),
      env_get(env2),
      root2,
      "linux",
      bad_stat,
      identity~,
    ) {
    Ok(_) => fail("a failing stat must fail the non-root start")
    Err(error) => {
      check(error.contains("stat -c %g"), error)
      check(error.contains("group"), error)
    }
  }
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: non-root kiri gets the socket group and group 0; root kiri gets none" {
  let root = @fs.tmpdir(prefix="limes-cli-start-kiri-groups-")
  install_fake(root, "kiri")
  fake_mark(root, "kiri", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Kiri,
    Some(resolved_console_socket(root)),
  )
  let identity = ConsoleIdentity::{
    uid: "2001",
    gid: "2002",
    socket_gid: Some("998"),
  }
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity~,
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared.run_spec.user, "2001:2002")
  @debug.assert_eq(prepared.run_spec.group_add, ["998", "0"])
  @debug.assert_eq(prepared.run_spec.userns_keep_id, false)
  @debug.assert_eq(
    env_map_of(prepared.env).get("LIMES_LAUNCHER_USER"),
    Some("2001:2002"),
  )
  let args = console_run_argv(prepared.run_spec)
  @debug.assert_eq(group_add_args(args), ["998", "0"])
  check(!has_arg(args, "--userns=keep-id"), "kiri no keep-id")
  @fs.remove(root, recursive=true, allow_missing=true)

  // A root bootstrap on Kiri needs no supplementary groups.
  let root2 = @fs.tmpdir(prefix="limes-cli-start-kiri-root-")
  install_fake(root2, "kiri")
  fake_mark(root2, "kiri", "has-image")
  let _ = create_socket_placeholder(root2)
  let env2 = write_start_fixture(
    root2,
    @launcher.RuntimeProfile::Kiri,
    Some(resolved_console_socket(root2)),
  )
  let prepared2 = match
    prepare_start_with(
      start_options(root2),
      env_get(env2),
      root2,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared2.run_spec.userns_keep_id, false)
  @debug.assert_eq(prepared2.run_spec.group_add, [])
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: rootful podman omits keep-id and uses the root console user" {
  let root = @fs.tmpdir(prefix="limes-cli-start-podman-rootful-")
  install_fake(root, "podman")
  fake_mark(root, "podman", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Podman,
    Some(resolved_console_socket(root)),
  )
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared.run_spec.user, "0:0")
  @debug.assert_eq(prepared.run_spec.userns_keep_id, false)
  @debug.assert_eq(prepared.run_spec.group_add, [])
  let args = console_run_argv(prepared.run_spec)
  check(!has_arg(args, "--userns=keep-id"), "rootful podman no keep-id")
  check(!has_arg(args, "--group-add"), "rootful podman no group-add")
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: unsafe state homes are refused before any runtime call" {
  let root = @fs.tmpdir(prefix="limes-cli-start-unsafe-home-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  let user_home = @launcher.join_path(root, "user-home")
  let cases : Array[(String, String)] = [
    ("/", "filesystem root"),
    ("/tmp", "/tmp"),
    ("/root", "/root"),
    (user_home, "HOME"),
  ]
  for pair in cases {
    let (home, needle) = pair
    env.set("LIMES_HOME", home)
    match
      prepare_start_with(
        start_options(root),
        env_get(env),
        root,
        "linux",
        unexpected_runner,
        identity=ConsoleIdentity::root(),
      ) {
      Ok(_) => fail("unsafe state home must be refused: " + home)
      Err(error) => {
        check(error.contains("unsafe"), error)
        check(error.contains(needle), error)
      }
    }
  }
  // The normal default (~/.limes) still prepares.
  env.set("LIMES_HOME", @launcher.join_path(user_home, ".limes"))
  match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => ()
    Err(error) => fail("a normal ~/.limes state home must still work: " + error)
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight matrix: rootful vs rootless Podman console argv and groups (non-1000 user)" {
  for
    profile in [
      @launcher.RuntimeProfile::Podman,
      @launcher.RuntimeProfile::Docker,
      @launcher.RuntimeProfile::Kiri,
    ] {
    for console_is_root in [true, false] {
      let root = @fs.tmpdir(prefix="limes-cli-matrix-")
      install_fake(root, profile.as_str())
      fake_mark(root, profile.as_str(), "has-image")
      let _ = create_socket_placeholder(root)
      let env = write_start_fixture(
        root,
        profile,
        Some(resolved_console_socket(root)),
      )
      let identity = if console_is_root {
        ConsoleIdentity::root()
      } else {
        ConsoleIdentity::{ uid: "2001", gid: "2002", socket_gid: Some("998"), }
      }
      let prepared = match
        prepare_start_with(
          start_options(root),
          env_get(env),
          root,
          "linux",
          unexpected_runner,
          identity~,
        ) {
        Ok(value) => value
        Err(error) => {
          fail(error)
          empty_start_prepared()
        }
      }
      let args = console_run_argv(prepared.run_spec)
      let case = "\{profile.as_str()} console_is_root=\{console_is_root}"
      let is_podman = profile is @launcher.RuntimeProfile::Podman
      let keep_id = is_podman && !console_is_root
      check(
        has_arg(args, "--userns=keep-id") == keep_id,
        "console keep-id expectation for \{case}",
      )
      if console_is_root {
        @debug.assert_eq(prepared.run_spec.user, "0:0")
        @debug.assert_eq(group_add_args(args), [])
      } else {
        @debug.assert_eq(prepared.run_spec.user, "2001:2002")
        let expected_groups = if is_podman {
          []
        } else if profile is @launcher.RuntimeProfile::Kiri {
          ["998", "0"]
        } else {
          ["998"]
        }
        @debug.assert_eq(group_add_args(args), expected_groups)
      }
      @fs.remove(root, recursive=true, allow_missing=true)
    }
  }
}

///|
#cfg(not(platform="windows"))
async test "start preflight: podman adds keep-id, defaults the rootless socket and skips group-add" {
  let root = @fs.tmpdir(prefix="limes-cli-start-podman-")
  install_fake(root, "podman")
  fake_mark(root, "podman", "has-image")
  let env = write_start_fixture(root, @launcher.RuntimeProfile::Podman, None)
  let xdg = @launcher.join_path(root, "xdg")
  let socket_dir = @launcher.join_path(xdg, "podman")
  @fs.mkdir(socket_dir, recursive=true, allow_existing=true)
  let socket_path = @launcher.join_path(socket_dir, "podman.sock")
  @fs.write_text(socket_path, "")
  let env = env_without(env, ["LIMES_CONSOLE_SOCKET"])
  env.set("XDG_RUNTIME_DIR", xdg)
  let identity = ConsoleIdentity::{
    uid: "1001",
    gid: "1002",
    socket_gid: None,
  }
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity~,
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  let real_socket = @fs.realpath(socket_path) catch { _ => socket_path }
  @debug.assert_eq(prepared.socket, real_socket)
  @debug.assert_eq(prepared.run_spec.userns_keep_id, true)
  @debug.assert_eq(prepared.run_spec.group_add, [])
  @debug.assert_eq(prepared.run_spec.user, "1001:1002")
  @debug.assert_eq(
    env_map_of(prepared.env).get("LIMES_LAUNCHER_PROFILE"),
    Some("podman"),
  )
  let args = console_run_argv(prepared.run_spec)
  check(has_arg(args, "--userns=keep-id"), "podman keep-id")
  check(!has_arg(args, "--group-add"), "podman has no group-add")
  let expected_home = @launcher.join_path(
    @fs.realpath(root) catch {
      _ => root
    },
    "home",
  )
  // Podman auto SELinux is on in this test, so the state mount carries :z.
  check(
    mount_args(args).contains(expected_home + ":/state:z"),
    mount_args(args).join(" "),
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: person label, quotas, retention and file limits are forwarded; audit stays under /state" {
  let root = @fs.tmpdir(prefix="limes-cli-start-person-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [
    ("LIMES_PERSON_LABEL", "alice"),
    ("LIMES_MAX_SESSIONS_PER_OWNER", "4"),
    ("LIMES_MAX_SPEND_USD_PER_OWNER", "10.5"),
    ("LIMES_RETENTION_DAYS", "7"),
    ("LIMES_MAX_UPLOAD_BYTES", "1024"),
    ("LIMES_MAX_SESSION_SOURCE_BYTES", "4096"),
    ("LIMES_MAX_SOURCES", "8"),
    ("LIMES_MAX_ARTIFACT_BYTES", "2048"),
    ("LIMES_MAX_ARTIFACTS", "6"),
    ("LIMES_UPLOAD_TTL_SECONDS", "120"),
    ("LIMES_MAX_PREVIEW_BYTES", "512"),
    ("LIMES_MAX_TREE_ENTRIES", "50"),
    ("LIMES_MAX_TREE_DEPTH", "3"),
    ("LIMES_TOOLHOST_URL", "http://limes-toolhost:19876"),
    ("LIMES_TOOL_AUTO_GLOBAL", "1"),
    ("LIMES_TOOL_PROPOSALS", "0"),
    // A host audit path is not forwarded: the ledger stays under the mounted /state.
    ("LIMES_AUDIT_FILE", "/var/tmp/elsewhere.jsonl"),
  ])
  let env_map = env_map_of(prepared.env)
  @debug.assert_eq(env_map.get("LIMES_PERSON_LABEL"), Some("alice"))
  @debug.assert_eq(env_map.get("LIMES_CONSOLE_TOKEN_USER"), None)
  @debug.assert_eq(env_map.get("LIMES_MAX_SESSIONS_PER_OWNER"), Some("4"))
  @debug.assert_eq(env_map.get("LIMES_MAX_SPEND_USD_PER_OWNER"), Some("10.5"))
  @debug.assert_eq(env_map.get("LIMES_RETENTION_DAYS"), Some("7"))
  for
    (name, value) in [
      ("LIMES_MAX_UPLOAD_BYTES", "1024"),
      ("LIMES_MAX_SESSION_SOURCE_BYTES", "4096"),
      ("LIMES_MAX_SOURCES", "8"),
      ("LIMES_MAX_ARTIFACT_BYTES", "2048"),
      ("LIMES_MAX_ARTIFACTS", "6"),
      ("LIMES_UPLOAD_TTL_SECONDS", "120"),
      ("LIMES_MAX_PREVIEW_BYTES", "512"),
      ("LIMES_MAX_TREE_ENTRIES", "50"),
      ("LIMES_MAX_TREE_DEPTH", "3"),
      ("LIMES_TOOLHOST_URL", "http://limes-toolhost:19876"),
      ("LIMES_TOOL_AUTO_GLOBAL", "1"),
      ("LIMES_TOOL_PROPOSALS", "0"),
    ] {
    @debug.assert_eq(env_map.get(name), Some(value))
  }
  @debug.assert_eq(
    env_map.get("LIMES_AUDIT_FILE"),
    Some("/state/audit/usage.jsonl"),
  )
  let args = console_run_argv(prepared.run_spec)
  let env_args = env_pairs_in_argv(args)
  check(env_args.contains("LIMES_PERSON_LABEL=alice"), env_args.join(" "))
  check(
    !env_args.contains("LIMES_CONSOLE_TOKEN_USER=alice"),
    "the removed operator label env is never forwarded",
  )
  check(env_args.contains("LIMES_RETENTION_DAYS=7"), env_args.join(" "))
  check(
    !env_args.contains("LIMES_AUDIT_FILE=/var/tmp/elsewhere.jsonl"),
    "the host audit path must not replace the container path",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: SELinux is resolved on the host and passed on/off" {
  // Docker + auto + SELinux host: on, mounts get :z.
  let root = @fs.tmpdir(prefix="limes-cli-start-selinux-")
  let prepared = prepared_docker(
    root,
    ConsoleIdentity::root(),
    [],
    host_selinux=true,
  )
  @debug.assert_eq(prepared.selinux, true)
  @debug.assert_eq(
    env_map_of(prepared.env).get("LIMES_LAUNCHER_SELINUX"),
    Some("on"),
  )
  let args = console_run_argv(prepared.run_spec)
  let mounts = mount_args(args)
  check(mounts[0].has_suffix(":/state:z"), mounts.join(" "))
  check(mounts[1].has_suffix(":/config:ro,z"), mounts.join(" "))
  check(mounts[2].has_suffix(":/config/secrets:z"), mounts.join(" "))
  check(mounts[3].has_suffix(":/run/runtime.sock:ro"), mounts.join(" "))
  @fs.remove(root, recursive=true, allow_missing=true)

  // Operator off overrides host SELinux.
  let root2 = @fs.tmpdir(prefix="limes-cli-start-selinux-off-")
  let prepared2 = prepared_docker(
    root2,
    ConsoleIdentity::root(),
    [("LIMES_LAUNCHER_SELINUX", "off")],
    host_selinux=true,
  )
  @debug.assert_eq(prepared2.selinux, false)
  @debug.assert_eq(
    env_map_of(prepared2.env).get("LIMES_LAUNCHER_SELINUX"),
    Some("off"),
  )
  @fs.remove(root2, recursive=true, allow_missing=true)

  // Podman auto always labels on Linux, even when the host probe says no.
  let root3 = @fs.tmpdir(prefix="limes-cli-start-selinux-podman-")
  install_fake(root3, "podman")
  fake_mark(root3, "podman", "has-image")
  let _ = create_socket_placeholder(root3)
  let env3 = write_start_fixture(
    root3,
    @launcher.RuntimeProfile::Podman,
    Some(resolved_console_socket(root3)),
  )
  let prepared3 = match
    prepare_start_with(
      start_options(root3),
      env_get(env3),
      root3,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
      host_selinux=false,
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(prepared3.selinux, true)
  @fs.remove(root3, recursive=true, allow_missing=true)

  // Invalid mode is refused.
  let root4 = @fs.tmpdir(prefix="limes-cli-start-selinux-bad-")
  install_fake(root4, "docker")
  fake_mark(root4, "docker", "has-image")
  let _ = create_socket_placeholder(root4)
  let env4 = write_start_fixture(
    root4,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root4)),
  )
  env4.set("LIMES_LAUNCHER_SELINUX", "maybe")
  match
    prepare_start_with(
      start_options(root4),
      env_get(env4),
      root4,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("a bad LIMES_LAUNCHER_SELINUX must be refused")
    Err(error) => {
      check(error.contains("LIMES_LAUNCHER_SELINUX"), error)
      check(error.contains("auto"), error)
    }
  }
  @fs.remove(root4, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: secrets mount, toolhost image, person label and API base/style pass through; removed MCP env is ignored" {
  let root = @fs.tmpdir(prefix="limes-cli-start-secrets-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [
    ("LIMES_MCP_CONFIG_FILE", "/host/mcp/registry.json"),
    ("LIMES_MCP_SECRETS_DIR", "/host/mcp/secrets"),
    ("LIMES_TOOLHOST_IMAGE", "ghcr.io/xudaotutou/limes-toolhost:test"),
    ("LIMES_PERSON_LABEL", "bob"),
    ("LIMES_LAUNCHER_API_BASE", "http://host.docker.internal:3425/v1"),
    ("LIMES_LAUNCHER_API_STYLE", "anthropic"),
  ])
  let real_config = @fs.realpath(@launcher.join_path(root, "config")) catch {
    _ => @launcher.join_path(root, "config")
  }
  let real_secrets = @fs.realpath(@launcher.join_path(root, "config/secrets")) catch {
    _ => @launcher.join_path(root, "config/secrets")
  }
  @debug.assert_eq(prepared.run_spec.secrets_dir, Some(real_secrets))
  @debug.assert_eq(prepared.secrets_dir, real_secrets)
  let env_map = env_map_of(prepared.env)
  @debug.assert_eq(env_map.get("LIMES_MCP_CONFIG_FILE"), None)
  @debug.assert_eq(env_map.get("LIMES_MCP_SECRETS_DIR"), None)
  @debug.assert_eq(
    env_map.get("LIMES_CONSOLE_SECRETS_DIR"),
    Some("/config/secrets"),
  )
  @debug.assert_eq(
    env_map.get("LIMES_TOOLHOST_IMAGE"),
    Some("ghcr.io/xudaotutou/limes-toolhost:test"),
  )
  @debug.assert_eq(env_map.get("LIMES_PERSON_LABEL"), Some("bob"))
  @debug.assert_eq(
    env_map.get("LIMES_LAUNCHER_API_BASE"),
    Some("http://host.docker.internal:3425/v1"),
  )
  @debug.assert_eq(env_map.get("LIMES_LAUNCHER_API_STYLE"), Some("anthropic"))
  let args = console_run_argv(prepared.run_spec)
  let mounts = mount_args(args)
  @debug.assert_eq(mounts.length(), 4)
  check(mounts.contains(real_config + ":/config:ro"), mounts.join(" "))
  check(mounts.contains(real_secrets + ":/config/secrets"), mounts.join(" "))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: a bad API style is refused and removed MCP paths are ignored" {
  let root = @fs.tmpdir(prefix="limes-cli-start-badstyle-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  env.set("LIMES_MCP_CONFIG_FILE", "relative/registry.json")
  env.set("LIMES_MCP_SECRETS_DIR", "relative/secrets")
  // Removed MCP paths are ignored (no refusal, no mount) when the rest is valid.
  let prepared = match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      empty_start_prepared()
    }
  }
  @debug.assert_eq(env_map_of(prepared.env).get("LIMES_MCP_CONFIG_FILE"), None)
  @debug.assert_eq(env_map_of(prepared.env).get("LIMES_MCP_SECRETS_DIR"), None)
  env.set("LIMES_LAUNCHER_API_STYLE", "grpc")
  match
    prepare_start_with(
      start_options(root),
      env_get(env),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("a bad LIMES_LAUNCHER_API_STYLE must be refused")
    Err(error) => {
      check(error.contains("LIMES_LAUNCHER_API_STYLE"), error)
      check(error.contains("openai"), error)
    }
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start container: creates the network, runs the built argv, forwards tokens via env and waits for health" {
  let root = @fs.tmpdir(prefix="limes-cli-start-run-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health_ports : Array[Int32] = []
  let health = async fn(port : Int32) -> Bool {
    let _ = @async.sleep(0)
    health_ports.push(port)
    true
  }
  let started = match
    start_container_with(prepared, runner, health, health_timeout_ms=500) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      RunningConsole::{ name: "", port: 0, url: "", }
    }
  }
  @debug.assert_eq(started.name, "limes-console")
  @debug.assert_eq(started.port, 18991)
  @debug.assert_eq(started.url, "http://127.0.0.1:18991/")
  @debug.assert_eq(health_ports, [18991])
  // inspect (absent) -> network inspect (absent) -> network create -> run.
  @debug.assert_eq(calls.length(), 4)
  check(calls[0].has_suffix("inspect limes-console"), calls[0])
  check(calls[1].contains(" network inspect limes-console-net"), calls[1])
  check(
    calls[2].contains(
      " network create --label limes/console-network=limes-launcher limes-console-net",
    ),
    calls[2],
  )
  check(calls[3].contains(" run -d --name limes-console "), calls[3])
  // The run argv is exactly the pure builder's, with console image last.
  let expected_args = console_run_argv(prepared.run_spec)
  let expected = prepared.config.command + " " + expected_args.join(" ")
  @debug.assert_eq(calls[3], expected)
  check(calls[3].has_suffix(" limes-console:dev"), calls[3])
  // Tokens are forwarded by name from the run child's environment, never argv.
  check(!calls[3].contains(prepared.token), "token not in argv")
  check(!calls[3].contains(prepared.mcp_token), "MCP token not in argv")
  let run_env = envs[3]
  @debug.assert_eq(run_env.get("LIMES_CONSOLE_TOKEN"), Some(prepared.token))
  @debug.assert_eq(
    run_env.get("LIMES_MCP_INTERNAL_TOKEN"),
    Some(prepared.mcp_token),
  )
  @debug.assert_eq(run_env.get("LIMES_API_KEY"), None)
  // The socket is a placeholder file here; no stat is needed for a root bootstrap.
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "ensure console network: creates labeled network, reuses owned, refuses foreign or missing labels" {
  let calls : Array[String] = []
  let mut inspect_exit = 1
  let mut inspect_body = ""
  let mut create_exit = 0
  let mut first_inspect_absent = false
  let runner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    if args.length() >= 2 && args[0] == "network" && args[1] == "inspect" {
      if first_inspect_absent {
        first_inspect_absent = false
        return Ok(@launcher.CommandOutput::{
          exit_code: 1,
          stdout: "",
          stderr: "Error: No such network",
        })
      }
      Ok(@launcher.CommandOutput::{
        exit_code: inspect_exit,
        stdout: inspect_body,
        stderr: "",
      })
    } else if args.length() >= 2 && args[0] == "network" && args[1] == "create" {
      Ok(@launcher.CommandOutput::{
        exit_code: create_exit,
        stdout: "",
        stderr: "create failed",
      })
    } else {
      Err("unexpected command: " + program + " " + args.join(" "))
    }
  }
  // 1. Missing network: create it with the ownership label.
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => ()
    Err(error) => fail("creating a missing network failed: " + error)
  }
  @debug.assert_eq(calls.length(), 2)
  check(calls[0].contains("network inspect limes-console-net"), calls[0])
  check(
    calls[1].contains(
      "network create --label limes/console-network=limes-launcher limes-console-net",
    ),
    calls[1],
  )
  // 2. Existing network with our label: reused, no create.
  let mark_owned = calls.length()
  inspect_exit = 0
  inspect_body = network_inspect_body(Some(owned_network_labels()))
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => ()
    Err(error) => fail("reusing our network should succeed: " + error)
  }
  @debug.assert_eq(calls.length(), mark_owned + 1)
  check(calls[mark_owned].contains("network inspect"), calls[mark_owned])
  // 3. Existing network without Labels: refused, naming the required label.
  let mark_missing = calls.length()
  inspect_body = network_inspect_body(None)
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => fail("a same-named network with no labels must be refused")
    Err(error) => {
      check(error.contains("refusing to reuse"), error)
      check(error.contains("limes/console-network=limes-launcher"), error)
      check(error.contains("Nothing was changed"), error)
    }
  }
  @debug.assert_eq(calls.length(), mark_missing + 1)
  // 4. Existing network with a different label: refused.
  let mark_other = calls.length()
  inspect_body = network_inspect_body(
    Some(Map([("limes/console-network", "someone-else")])),
  )
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => fail("a same-named network with another label must be refused")
    Err(error) => {
      check(error.contains("refusing to reuse"), error)
      check(error.contains("limes/console-network=limes-launcher"), error)
    }
  }
  @debug.assert_eq(calls.length(), mark_other + 1)
  // 5. Unreadable inspect output cannot prove ownership: refused, naming the label.
  let mark_unreadable = calls.length()
  inspect_body = "not json"
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => fail("unreadable network inspect output must be refused")
    Err(error) => {
      check(error.contains("refusing to reuse"), error)
      check(error.contains("limes/console-network=limes-launcher"), error)
    }
  }
  @debug.assert_eq(calls.length(), mark_unreadable + 1)
  // 6. Create race: our network appears after a failed create -> accepted.
  let mark_race_ok = calls.length()
  inspect_exit = 0
  create_exit = 1
  inspect_body = network_inspect_body(Some(owned_network_labels()))
  first_inspect_absent = true
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => ()
    Err(error) =>
      fail("a create race with our labeled network should succeed: " + error)
  }
  @debug.assert_eq(calls.length(), mark_race_ok + 3)
  check(
    calls[mark_race_ok + 1].contains("network create"),
    calls[mark_race_ok + 1],
  )
  check(
    calls[mark_race_ok + 2].contains("network inspect"),
    calls[mark_race_ok + 2],
  )
  // 7. Create race lost to a foreign network: refused.
  let mark_race_foreign = calls.length()
  inspect_body = network_inspect_body(None)
  first_inspect_absent = true
  match ensure_console_network(runner, "docker", "limes-console-net") {
    Ok(_) => fail("a create race with a foreign network must be refused")
    Err(error) => {
      check(error.contains("refusing to reuse"), error)
      check(error.contains("limes/console-network=limes-launcher"), error)
    }
  }
  @debug.assert_eq(calls.length(), mark_race_foreign + 3)
}

///|
#cfg(not(platform="windows"))
async test "start container: reuses only an owned network and refuses a foreign same-named network before run" {
  let root = @fs.tmpdir(prefix="limes-cli-start-netlabel-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  // Owned network already exists: reused without a create.
  let state = FakeRuntimeState::new()
  state.network_exists = true
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health = async fn(_port : Int32) -> Bool {
    let _ = @async.sleep(0)
    true
  }
  match start_container_with(prepared, runner, health, health_timeout_ms=500) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  check(
    call_index_of(calls, " network create") < 0,
    "an owned network must be reused: " + calls.join("; "),
  )
  @fs.remove(root, recursive=true, allow_missing=true)

  // Same name without a label: refused before any create or run.
  let root2 = @fs.tmpdir(prefix="limes-cli-start-foreignnet-")
  let prepared2 = prepared_docker(root2, ConsoleIdentity::root(), [])
  let state2 = FakeRuntimeState::new()
  state2.network_exists = true
  state2.network_inspect_body = network_inspect_body(None)
  let calls2 : Array[String] = []
  let envs2 : Array[Map[String, String]] = []
  let runner2 = fake_runtime(state2, calls2, envs2)
  match
    start_container_with(prepared2, runner2, health, health_timeout_ms=500) {
    Ok(_) => fail("a foreign same-named network must be refused")
    Err(error) => {
      check(error.contains("refusing to reuse"), error)
      check(error.contains("limes/console-network=limes-launcher"), error)
      check(error.contains("Nothing was changed"), error)
    }
  }
  @debug.assert_eq(calls2.length(), 2)
  check(calls2[0].has_suffix("inspect limes-console"), calls2[0])
  check(calls2[1].contains("network inspect limes-console-net"), calls2[1])
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start container: replaces an owned console (stop+rm) before running" {
  let root = @fs.tmpdir(prefix="limes-cli-start-replace-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  state.existing = Some(owned_inspect_body(true, 0))
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health = async fn(_port : Int32) -> Bool {
    let _ = @async.sleep(0)
    true
  }
  match start_container_with(prepared, runner, health, health_timeout_ms=500) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let inspect_index = call_index_of(calls, " inspect limes-console")
  let stop_index = call_index_of(calls, " stop limes-console")
  let rm_index = call_index_of(calls, " rm -f limes-console")
  let run_index = call_index_of(calls, " run -d --name limes-console ")
  check(inspect_index == 0, calls.join("\n"))
  check(stop_index > inspect_index, calls.join("\n"))
  check(rm_index > stop_index, calls.join("\n"))
  check(run_index > rm_index, calls.join("\n"))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start container: refuses a foreign same-named container and touches nothing" {
  let root = @fs.tmpdir(prefix="limes-cli-start-foreign-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  // Same name, but owned by the Windows launcher, not this entry.
  let state = FakeRuntimeState::new()
  state.existing = Some(
    inspect_json_body(
      [
        ("app.kubernetes.io/name", "limes"),
        ("limes/console-role", "console"),
        ("limes/console-managed-by", "limes-launcher"),
      ],
      true,
      0,
    ),
  )
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health = async fn(_port : Int32) -> Bool {
    let _ = @async.sleep(0)
    true
  }
  match start_container_with(prepared, runner, health, health_timeout_ms=500) {
    Ok(_) => fail("a foreign limes-console must be refused")
    Err(error) => {
      check(error.contains("refusing to replace"), error)
      check(error.contains("limes/console-managed-by=limes-console"), error)
      check(error.contains("Nothing was changed"), error)
    }
  }
  // Only the initial inspect ran: no stop, rm, network create or run.
  @debug.assert_eq(calls.length(), 1)
  check(calls[0].has_suffix("inspect limes-console"), calls[0])
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start container: health failure prints redacted logs and removes the new container" {
  let root = @fs.tmpdir(prefix="limes-cli-start-unhealthy-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  state.post_running = true
  state.logs_body = "console boot failed; token=" +
    prepared.token +
    " mcp=" +
    prepared.mcp_token +
    "\n"
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health = async fn(_port : Int32) -> Bool {
    let _ = @async.sleep(0)
    false
  }
  match
    start_container_with(
      prepared,
      runner,
      health,
      health_timeout_ms=30,
      health_poll_ms=5,
    ) {
    Ok(_) => fail("an unhealthy console must fail the start")
    Err(error) => {
      check(error.contains("did not answer /api/health"), error)
      check(error.contains("last container logs"), error)
      check(error.contains("[redacted]"), error)
      check(!error.contains(prepared.token), "token must be redacted")
      check(!error.contains(prepared.mcp_token), "MCP token must be redacted")
      check(error.contains("token=[redacted]"), error)
    }
  }
  check(
    call_index_of(calls, " logs --tail 60 limes-console") >= 0,
    calls.join("\n"),
  )
  check(call_index_of(calls, " rm -f limes-console") >= 0, calls.join("\n"))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start container: a container that exits during the health wait is reported" {
  let root = @fs.tmpdir(prefix="limes-cli-start-exitearly-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  state.post_running = false
  state.post_exit = 1
  state.logs_body = "fatal: bad config\n"
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let health = async fn(_port : Int32) -> Bool {
    let _ = @async.sleep(0)
    false
  }
  match
    start_container_with(
      prepared,
      runner,
      health,
      health_timeout_ms=500,
      health_poll_ms=5,
    ) {
    Ok(_) => fail("a container that exits during the health wait must fail")
    Err(error) => {
      check(error.contains("exited before /api/health became ready"), error)
      check(error.contains("exit code 1"), error)
      check(error.contains("fatal: bad config"), error)
    }
  }
  check(call_index_of(calls, " rm -f limes-console") >= 0, calls.join("\n"))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "wait for console: SIGINT/SIGTERM stops and removes the container" {
  let root = @fs.tmpdir(prefix="limes-cli-wait-signal-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  state.existing = Some(owned_inspect_body(true, 0))
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let signal = fn() -> Bool { true }
  match wait_for_console_with(prepared, runner, signal, poll_interval_ms=5) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // Container still running -> stop, then rm; the console container is gone.
  check(call_index_of(calls, " stop limes-console") >= 0, calls.join("\n"))
  check(call_index_of(calls, " rm -f limes-console") >= 0, calls.join("\n"))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "wait for console: a self-exiting container is reported non-zero and left for inspection" {
  let root = @fs.tmpdir(prefix="limes-cli-wait-exit-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let state = FakeRuntimeState::new()
  state.existing = Some(owned_inspect_body(false, 7))
  state.logs_body = "panic: oh no\n"
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let no_signal = fn() -> Bool { false }
  match wait_for_console_with(prepared, runner, no_signal, poll_interval_ms=5) {
    Ok(_) => fail("a self-exiting console must fail the blocking start")
    Err(error) => {
      check(error.contains("stopped before this process was signalled"), error)
      check(error.contains("exit code 7"), error)
      check(error.contains("left in place"), error)
      check(error.contains("panic: oh no"), error)
    }
  }
  check(
    call_index_of(calls, " rm -f limes-console") < 0,
    "a self-exited container is left in place",
  )
  check(
    call_index_of(calls, " stop limes-console") < 0,
    "nothing to stop when it already exited",
  )
  @fs.remove(root, recursive=true, allow_missing=true)

  // A container that vanished is also a clear error.
  let root2 = @fs.tmpdir(prefix="limes-cli-wait-gone-")
  let prepared2 = prepared_docker(root2, ConsoleIdentity::root(), [])
  let state2 = FakeRuntimeState::new()
  let calls2 : Array[String] = []
  let envs2 : Array[Map[String, String]] = []
  let runner2 = fake_runtime(state2, calls2, envs2)
  match
    wait_for_console_with(prepared2, runner2, no_signal, poll_interval_ms=5) {
    Ok(_) => fail("a vanished container must fail the blocking start")
    Err(error) => {
      check(error.contains("disappeared"), error)
      check(error.contains("nothing left to watch"), error)
    }
  }
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "down: absent is ok; owned is stopped and removed; foreign is refused; config is required" {
  // Absent.
  let root = @fs.tmpdir(prefix="limes-cli-down-absent-")
  install_fake(root, "docker")
  let env = write_start_fixture(root, @launcher.RuntimeProfile::Docker, None)
  let state = FakeRuntimeState::new()
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner = fake_runtime(state, calls, envs)
  let options = DownOptions::default()
  options.config_dir = Some(config_dir(root))
  let outcome = match down_with(options, env_get(env), root, "linux", runner) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      DownOutcome::Absent
    }
  }
  @debug.assert_eq(outcome, DownOutcome::Absent)
  // The console and then the managed toolhost are inspected; neither exists.
  @debug.assert_eq(calls.length(), 2)
  check(calls[0].has_suffix("inspect limes-console"), calls[0])
  check(calls[1].has_suffix("inspect limes-toolhost"), calls[1])
  @fs.remove(root, recursive=true, allow_missing=true)

  // Owned and running: stop, rm.
  let root2 = @fs.tmpdir(prefix="limes-cli-down-owned-")
  install_fake(root2, "docker")
  let env2 = write_start_fixture(root2, @launcher.RuntimeProfile::Docker, None)
  let state2 = FakeRuntimeState::new()
  state2.existing = Some(owned_inspect_body(true, 0))
  let calls2 : Array[String] = []
  let envs2 : Array[Map[String, String]] = []
  let runner2 = fake_runtime(state2, calls2, envs2)
  let options2 = DownOptions::default()
  options2.config_dir = Some(config_dir(root2))
  let outcome2 = match
    down_with(options2, env_get(env2), root2, "linux", runner2) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      DownOutcome::Absent
    }
  }
  @debug.assert_eq(outcome2, DownOutcome::Removed)
  check(call_index_of(calls2, " stop limes-console") >= 0, calls2.join("\n"))
  check(call_index_of(calls2, " rm -f limes-console") >= 0, calls2.join("\n"))
  // Only the console container is stopped/removed: the toolhost is inspected (and its
  // labels do not match here), never removed.
  check(call_index_of(calls2, "inspect limes-toolhost") >= 0, calls2.join("\n"))
  for call in calls2 {
    if call.contains(" stop ") || call.contains(" rm ") {
      check(
        call.contains("limes-console"),
        "down stops/removes only the console here: " + call,
      )
    }
  }
  @fs.remove(root2, recursive=true, allow_missing=true)

  // Foreign same-named container: refused, nothing removed.
  let root3 = @fs.tmpdir(prefix="limes-cli-down-foreign-")
  install_fake(root3, "docker")
  let env3 = write_start_fixture(root3, @launcher.RuntimeProfile::Docker, None)
  let state3 = FakeRuntimeState::new()
  state3.existing = Some(
    inspect_json_body(
      [
        ("app.kubernetes.io/name", "limes"),
        ("limes/console-role", "console"),
        ("limes/console-managed-by", "limes-launcher"),
      ],
      true,
      0,
    ),
  )
  let calls3 : Array[String] = []
  let envs3 : Array[Map[String, String]] = []
  let runner3 = fake_runtime(state3, calls3, envs3)
  let options3 = DownOptions::default()
  options3.config_dir = Some(config_dir(root3))
  match down_with(options3, env_get(env3), root3, "linux", runner3) {
    Ok(_) => fail("down must refuse a foreign same-named container")
    Err(error) => {
      check(error.contains("refusing to remove"), error)
      check(error.contains("limes/console-managed-by=limes-console"), error)
      check(error.contains("foreign containers are never touched"), error)
    }
  }
  @debug.assert_eq(calls3.length(), 2)
  check(calls3[0].has_suffix("inspect limes-console"), calls3[0])
  check(calls3[1].has_suffix("inspect limes-toolhost"), calls3[1])
  @fs.remove(root3, recursive=true, allow_missing=true)

  // No config.json: clear error before touching the runtime.
  let root4 = @fs.tmpdir(prefix="limes-cli-down-noconfig-")
  let env4 = runtime_env(root4, [])
  let calls4 : Array[String] = []
  let envs4 : Array[Map[String, String]] = []
  let runner4 = fake_runtime(FakeRuntimeState::new(), calls4, envs4)
  let options4 = DownOptions::default()
  options4.config_dir = Some(config_dir(root4))
  match down_with(options4, env_get(env4), root4, "linux", runner4) {
    Ok(_) => fail("down without config.json must fail")
    Err(error) => {
      check(error.contains("no config.json at"), error)
      check(error.contains("limes-console setup"), error)
    }
  }
  @debug.assert_eq(calls4.length(), 0)
  @fs.remove(root4, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "down: an owned managed toolhost is removed; a foreign one is never touched" {
  let root = @fs.tmpdir(prefix="limes-cli-down-toolhost-")
  install_fake(root, "docker")
  let env = write_start_fixture(root, @launcher.RuntimeProfile::Docker, None)
  let options = DownOptions::default()
  options.config_dir = Some(config_dir(root))
  let toolhost_labels : Array[(String, String)] = @launcher.toolhost_labels()
  // Owned toolhost: no console container, an owned limes-toolhost that is running.
  let calls : Array[String] = []
  let owned_runner : ProgramRunner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    let name = if args.length() > 1 { args[1] } else { "" }
    if args.length() > 0 && args[0] == "inspect" {
      if name == "limes-toolhost" {
        Ok(@launcher.CommandOutput::{
          exit_code: 0,
          stdout: inspect_json_body(toolhost_labels, true, 0),
          stderr: "",
        })
      } else {
        Ok(@launcher.CommandOutput::{
          exit_code: 1,
          stdout: "",
          stderr: "Error: No such container: " + name + "\n",
        })
      }
    } else {
      Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "", stderr: "", })
    }
  }
  let outcome = match
    down_with(options, env_get(env), root, "linux", owned_runner) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      DownOutcome::Absent
    }
  }
  @debug.assert_eq(outcome, DownOutcome::Absent)
  check(call_index_of(calls, "inspect limes-toolhost") >= 0, calls.join("\n"))
  check(call_index_of(calls, " stop limes-toolhost") >= 0, calls.join("\n"))
  check(call_index_of(calls, " rm -f limes-toolhost") >= 0, calls.join("\n"))
  @fs.remove(root, recursive=true, allow_missing=true)

  // Foreign toolhost: labels are not this console's, so it is never stopped or removed.
  let root2 = @fs.tmpdir(prefix="limes-cli-down-toolhost-foreign-")
  install_fake(root2, "docker")
  let env2 = write_start_fixture(root2, @launcher.RuntimeProfile::Docker, None)
  let calls2 : Array[String] = []
  let foreign_runner : ProgramRunner = async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls2.push(program + " " + args.join(" "))
    let name = if args.length() > 1 { args[1] } else { "" }
    if args.length() > 0 && args[0] == "inspect" {
      if name == "limes-toolhost" {
        Ok(@launcher.CommandOutput::{
          exit_code: 0,
          stdout: inspect_json_body(
            [
              ("app.kubernetes.io/name", "limes"),
              ("limes/console-role", "toolhost"),
            ],
            true,
            0,
          ),
          stderr: "",
        })
      } else {
        Ok(@launcher.CommandOutput::{
          exit_code: 1,
          stdout: "",
          stderr: "Error: No such container: " + name + "\n",
        })
      }
    } else {
      Ok(@launcher.CommandOutput::{ exit_code: 0, stdout: "", stderr: "", })
    }
  }
  let options2 = DownOptions::default()
  options2.config_dir = Some(config_dir(root2))
  match down_with(options2, env_get(env2), root2, "linux", foreign_runner) {
    Ok(outcome2) => @debug.assert_eq(outcome2, DownOutcome::Absent)
    Err(error) => fail(error)
  }
  check(call_index_of(calls2, "inspect limes-toolhost") >= 0, calls2.join("\n"))
  check(call_index_of(calls2, " rm -f limes-toolhost") < 0, calls2.join("\n"))
  check(call_index_of(calls2, " stop limes-toolhost") < 0, calls2.join("\n"))
  @fs.remove(root2, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "start preflight: an unpublishable port 0 is refused before probing" {
  let root = @fs.tmpdir(prefix="limes-cli-start-port0-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let _ = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
    listen="127.0.0.1:0",
  )
  match
    prepare_start_with(
      start_options(root),
      env_get(runtime_env(root, [])),
      root,
      "linux",
      unexpected_runner,
      identity=ConsoleIdentity::root(),
    ) {
    Ok(_) => fail("a port 0 listen address must be refused by start")
    Err(error) => {
      check(error.contains("port 0"), error)
      check(error.contains("cannot be published"), error)
      check(error.contains("setup --listen"), error)
    }
  }
  check(
    fake_log(root, "docker").length() == 0,
    "port 0 is refused before probing",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}
