///|
/// Pure-logic tests for the launcher: ids, handles, runtime profiles, Windows path
/// handling, SELinux resolution, argv construction, env parsing, Pod naming/labels,
/// manifests, diagnostics/event parsing and inspect parsing. No process is spawned.

///|
fn env_map(pairs : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in pairs {
    let (key, value) = pair
    map.set(key, value)
  }
  map
}

///|
fn config_from_env(
  pairs : Array[(String, String)],
) -> Result[LauncherSettings, String] {
  let vars = env_map(pairs)
  LauncherSettings::from_env(name => vars.get(name))
}

///|
fn check_pod_name(session : String, expected : String) -> Unit raise {
  match pod_name(session) {
    Ok(actual) => @debug.assert_eq(actual, expected)
    Err(error) => fail("pod_name failed: \{error}")
  }
}

///|
fn env_value(container : Json, name : String) -> String? {
  let entries = match json_get(container, "env") {
    Some(value) => json_array(value)
    None => None
  }
  match entries {
    Some(items) =>
      for item in items {
        if json_get_string(item, "name") == Some(name) {
          return json_get_string(item, "value")
        }
      }
    None => ()
  }
  None
}

///|
fn env_has(container : Json, name : String) -> Bool {
  match env_value(container, name) {
    Some(_) => true
    None => {
      let entries = match json_get(container, "env") {
        Some(value) => json_array(value)
        None => None
      }
      match entries {
        Some(items) =>
          for item in items {
            if json_get_string(item, "name") == Some(name) {
              return true
            }
          }
        None => ()
      }
      false
    }
  }
}

///|
fn find_volume(volumes : Array[Json], name : String) -> Json raise {
  for item in volumes {
    if json_get_string(item, "name") == Some(name) {
      return item
    }
  }
  fail("missing volume " + name)
}

///|
test "ids: ordinary components accepted, escaping and reserved names refused" {
  for id in ["demo", "s1765400000-1234", "a_b-c.d", "session with spaces"] {
    match validate_session_id(id) {
      Ok(_) => ()
      Err(error) => fail("\{debug_quote(id)} should be valid: \{error}")
    }
  }
  for
    id in [
      "",
      " ",
      "..",
      "../../etc",
      "/etc",
      "a/b",
      "a\\b",
      ".hidden",
      "a\u{0000}b",
      "line\nbreak",
      "x".repeat(129),
    ] {
    match validate_session_id(id) {
      Ok(_) => fail("\{debug_quote(id)} must be refused")
      Err(_) => ()
    }
  }
  match validate_session_id("../etc") {
    Err(error) =>
      if !error.contains("separator") {
        fail("the refusal should name the separator: \{error}")
      }
    Ok(_) => fail("expected refusal")
  }
}

///|
test "ids: generated ids have the timestamp-hex shape and do not collide" {
  let seen : Map[String, Bool] = Map([])
  for _ in 0..<50 {
    let id = generate_session_id()
    match validate_session_id(id) {
      Ok(_) => ()
      Err(error) => fail("generated id \{id} invalid: \{error}")
    }
    let parts : Array[String] = []
    for part in id.split("-") {
      parts.push(part.to_owned())
    }
    @debug.assert_eq(parts.length(), 2)
    @debug.assert_eq(parts[1].length(), 6)
    check(!seen.contains(id), "generated ids collided")
    seen.set(id, true)
  }
}

///|
test "handles: deterministic local pair, k8s Pod, and unknown backend refusal" {
  let handle = match handle_for_session("1a2b3c-abcdef") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(handle.backend, "local")
  @debug.assert_eq(handle.containers, [
    "limes-1a2b3c-abcdef", "limes-1a2b3c-abcdef-gateway",
  ])
  @debug.assert_eq(handle.runtime, Some("podman"))
  check(handle_for_session("../etc") is Err(_), "traversal handle must fail")
  check(handle_for_session("a/b") is Err(_), "separator handle must fail")
  check(container_names(".hidden") is Err(_), "hidden session name must fail")
  let pod = match handle_for_backend("1a2b3c-abcdef", "k8s") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(pod.backend, "k8s")
  @debug.assert_eq(pod.containers, ["limes-1a2b3c-abcdef"])
  check(
    handle_for_backend("1a2b3c-abcdef", "nomad") is Err(_),
    "unknown backend must fail",
  )
}

///|
test "profiles: aliases, command basename, .exe stripping and unknown fallback" {
  @debug.assert_eq(profile_from_command("podman"), RuntimeProfile::Podman)
  @debug.assert_eq(
    profile_from_command("/usr/bin/docker"),
    RuntimeProfile::Docker,
  )
  @debug.assert_eq(
    profile_from_command("/opt/kiri/bin/kiri"),
    RuntimeProfile::Kiri,
  )
  @debug.assert_eq(
    profile_from_command("C:\\Program Files\\kiri\\kiri.exe"),
    RuntimeProfile::Kiri,
  )
  @debug.assert_eq(profile_from_command("docker.EXE"), RuntimeProfile::Docker)
  @debug.assert_eq(
    profile_from_command("/usr/local/bin/podman-wrapper"),
    RuntimeProfile::Podman,
  )
  @debug.assert_eq(program_basename("a/b\\c"), "c")
  @debug.assert_eq(
    strip_windows_extended_prefix("\\\\?\\C:\\work\\x"),
    "C:\\work\\x",
  )
  @debug.assert_eq(
    strip_windows_extended_prefix("\\\\?\\UNC\\srv\\share"),
    "\\\\srv\\share",
  )
  @debug.assert_eq(strip_windows_extended_prefix("/tmp/work"), "/tmp/work")
  // A .cmd/.bat is run through cmd.exe on Windows, not executed directly.
  match program_for_command("C:\\tools\\kiri.cmd", "windows") {
    Ok((program, prefix)) => {
      @debug.assert_eq(program, "cmd.exe")
      @debug.assert_eq(prefix, ["/C", "C:\\tools\\kiri.cmd"])
    }
    Err(error) => fail(error)
  }
  match program_for_command("C:\\tools\\kiri.exe", "windows") {
    Ok((program, prefix)) => {
      @debug.assert_eq(program, "C:\\tools\\kiri.exe")
      @debug.assert_eq(prefix, [])
    }
    Err(error) => fail(error)
  }
  match program_for_command("/usr/bin/kiri", "linux") {
    Ok((program, prefix)) => {
      @debug.assert_eq(program, "/usr/bin/kiri")
      @debug.assert_eq(prefix, [])
    }
    Err(error) => fail(error)
  }
}

///|
test "selinux: pure resolution by profile, mode, platform and host" {
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Podman, SelinuxMode::Auto, "linux", false),
    true,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Docker, SelinuxMode::Auto, "linux", false),
    false,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Docker, SelinuxMode::Auto, "linux", true),
    true,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Kiri, SelinuxMode::Auto, "linux", true),
    true,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Podman, SelinuxMode::On, "windows", false),
    false,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Podman, SelinuxMode::On, "macos", false),
    false,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Docker, SelinuxMode::Off, "linux", true),
    false,
  )
  @debug.assert_eq(
    resolve_selinux(RuntimeProfile::Docker, SelinuxMode::On, "linux", false),
    true,
  )
  @debug.assert_eq(
    bind_mount("/srv/w", "/work", true, true),
    "/srv/w:/work:ro,z",
  )
  @debug.assert_eq(
    bind_mount("/srv/w", "/work", true, false),
    "/srv/w:/work:ro",
  )
  @debug.assert_eq(
    bind_mount("/srv/s", "/state/s", false, true),
    "/srv/s:/state/s:z",
  )
  @debug.assert_eq(
    bind_mount("/srv/s", "/state/s", false, false),
    "/srv/s:/state/s",
  )
  @debug.assert_eq(
    bind_mount("\\\\?\\C:\\work", "/work", true, false),
    "C:\\work:/work:ro",
  )
}

///|
#cfg(not(platform="windows"))
test "argv: podman agent and gateway keep the key out of argv and mounts correct" {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Local
  settings.profile = RuntimeProfile::Podman
  settings.image = "limes:test"
  settings.selinux = SelinuxMode::On
  settings.user = "1000:1000"
  let spec = SessionSpec::{
    task: "tidy the build",
    session: None,
    workspace: None,
    model: Some("test-model"),
    max_cost_usd: Some(1.5),
    owner: Some("alice"),
    session_token: "",
    grants: SessionGrants::new(),
    request_id: None,
    project_id: None,
    resume: false,
  }
  let agent = local_agent_arguments(
    settings, "1a2b3c-abcdef", "/srv/work", "/srv/home", "/srv/home/sessions/1a2b3c-abcdef",
    "/srv/home/human/1a2b3c-abcdef", "/srv/home/ephemeral/1a2b3c-abcdef", spec, "limes-1a2b3c-abcdef",
    "1a2b3c-abcdef", true,
  )
  @debug.assert_eq(agent[0], "run")
  @debug.assert_eq(agent[1], "-d")
  @debug.assert_eq(agent[2], "--name")
  @debug.assert_eq(agent[3], "limes-1a2b3c-abcdef")
  check(array_has(agent, "--userns=keep-id"), "podman keeps the user namespace")
  check(array_has(agent, "--user"), "podman gets --user")
  check(array_has(agent, "1000:1000"), "the default user spec is passed")
  check(array_has(agent, "--cap-drop=ALL"), "capabilities dropped")
  check(array_has(agent, "--pids-limit=256"), "pids limit")
  check(array_has(agent, "--memory=1g"), "memory limit")
  check(array_has(agent, "--cpus=1"), "cpu limit")
  check(array_has(agent, "--read-only"), "read-only root")
  check(array_has(agent, "/tmp:rw,size=64m"), "tmpfs")
  check(
    array_has(agent, "/srv/work:/work:ro,z"),
    "workspace is a read-only seed",
  )
  check(array_has(agent, "/srv/home:/state:ro,z"), "state is read-only")
  check(
    array_has(
      agent, "/srv/home/sessions/1a2b3c-abcdef:/state/sessions/1a2b3c-abcdef:z",
    ),
    "session dir is writable",
  )
  check(
    array_has(
      agent, "/srv/home/ephemeral/1a2b3c-abcdef:/state/ephemeral/1a2b3c-abcdef:z",
    ),
    "ephemeral dir is writable",
  )
  check(
    array_has(agent, "/srv/home/human/1a2b3c-abcdef:/human:ro,z"),
    "human is read-only",
  )
  check(
    array_has(agent, "/srv/home/skills:/skills:ro,z"),
    "home/skills is read-only at /skills",
  )
  for
    expected in [
      "app.kubernetes.io/name=limes", "limes/session=1a2b3c-abcdef", "limes/managed-by=console",
      "LIMES_LLM_PROXY=1", "LIMES_API_BASE=http://127.0.0.1:18990/v1", "LIMES_HOME=/state",
      "LIMES_WORKDIR=/work", "LIMES_EPHEMERAL=1", "LIMES_HUMAN_DIR=/human", "LIMES_SKILLS=/skills",
      "LIMES_MODEL=test-model", "LIMES_MAX_COST=1.5",
    ] {
    check(array_has(agent, expected), "agent argv missing \{expected}")
  }
  @debug.assert_eq(agent[agent.length() - 4], "run")
  @debug.assert_eq(agent[agent.length() - 3], "--session")
  @debug.assert_eq(agent[agent.length() - 2], "1a2b3c-abcdef")
  @debug.assert_eq(agent[agent.length() - 1], "tidy the build")
  check(!array_has(agent, "LIMES_API_KEY"), "agent argv must not name the key")
  check(
    !contains(agent.join(" "), "LIMES_LEDGER_OWNER"),
    "agent must not get ledger owner",
  )
  check(
    !contains(agent.join(" "), "LIMES_API_BASE=http://magpie"),
    "agent no provider base",
  )

  let audit = match audit_mount("/srv/home/audit/usage.jsonl", "linux") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(audit.host_dir, "/srv/home/audit")
  @debug.assert_eq(audit.host_file, "/srv/home/audit/usage.jsonl")
  @debug.assert_eq(audit.container_file, "/audit/usage.jsonl")
  let gateway = local_gateway_arguments(
    settings, "limes-1a2b3c-abcdef-gateway", "limes-1a2b3c-abcdef", spec, "1a2b3c-abcdef",
    "1a2b3c-abcdef", audit, true,
  )
  check(
    array_has(gateway, "--network=container:limes-1a2b3c-abcdef"),
    "gateway shares the agent network namespace",
  )
  check(
    array_has(gateway, "LIMES_GATEWAY_LISTEN=127.0.0.1:18990"),
    "gateway listen",
  )
  let mut found_key = false
  for i in 1..<gateway.length() {
    if gateway[i] == "LIMES_API_KEY" {
      @debug.assert_eq(gateway[i - 1], "-e")
      found_key = true
    }
  }
  check(found_key, "gateway argv names the key variable")
  check(
    !contains(gateway.join(" "), "LIMES_API_KEY="),
    "key must not be a NAME=value argv",
  )
  check(
    array_has(gateway, "LIMES_LEDGER_OWNER=alice"),
    "gateway gets the owner",
  )
  // The audit ledger is mounted rw at /audit in the gateway only, and the gateway's
  // LIMES_AUDIT_FILE names the file under /audit that the console reads on the host.
  check(
    array_has(gateway, "/srv/home/audit:/audit:z"),
    "gateway mounts the audit directory rw with SELinux labelling",
  )
  check(
    array_has(gateway, "LIMES_AUDIT_FILE=/audit/usage.jsonl"),
    "gateway ledger path matches the console audit file",
  )
  check(
    !contains(agent.join(" "), "/audit"),
    "agent never mounts the audit directory",
  )
  check(
    !contains(agent.join(" "), "LIMES_AUDIT_FILE"),
    "agent never sees the audit ledger variable",
  )
  @debug.assert_eq(gateway[gateway.length() - 3], "--entrypoint")
  @debug.assert_eq(gateway[gateway.length() - 2], gateway_entrypoint)
  @debug.assert_eq(gateway[gateway.length() - 1], "limes:test")
  check(array_has(gateway, "app.kubernetes.io/name=limes"), "gateway labels")
  check(!array_has(gateway, "--user"), "gateway keeps the image user")
}

///|
test "argv: --resume is emitted only for a SessionSpec marked resume" {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Local
  settings.profile = RuntimeProfile::Docker
  settings.image = "limes:test"
  settings.selinux = SelinuxMode::Off
  let plain = SessionSpec::new("new task")
  @debug.assert_eq(plain.resume, false)
  let default_spec : SessionSpec = Default::default()
  @debug.assert_eq(default_spec.resume, false)
  let plain_args = local_agent_arguments(
    settings, "session-1", "/srv/work", "/srv/home", "/srv/home/sessions/session-1",
    "/srv/home/human/session-1", "/srv/home/ephemeral/session-1", plain, "limes-session-1",
    "session-1", false,
  )
  check(!array_has(plain_args, "--resume"), "new session passes no --resume")
  @debug.assert_eq(plain_args[plain_args.length() - 4], "run")
  @debug.assert_eq(plain_args[plain_args.length() - 3], "--session")
  @debug.assert_eq(plain_args[plain_args.length() - 2], "session-1")
  @debug.assert_eq(plain_args[plain_args.length() - 1], "new task")

  let follow_up = SessionSpec::new("follow-up task")
  follow_up.resume = true
  follow_up.session = Some("session-1")
  let args = local_agent_arguments(
    settings, "session-1", "/srv/work", "/srv/home", "/srv/home/sessions/session-1",
    "/srv/home/human/session-1", "/srv/home/ephemeral/session-1", follow_up, "limes-session-1",
    "session-1", false,
  )
  @debug.assert_eq(args[args.length() - 5], "run")
  @debug.assert_eq(args[args.length() - 4], "--session")
  @debug.assert_eq(args[args.length() - 3], "session-1")
  @debug.assert_eq(args[args.length() - 2], "--resume")
  @debug.assert_eq(args[args.length() - 1], "follow-up task")
}

///|
test "k8s manifest: an explicit resume is refused, never silently dropped" {
  let settings = manifest_settings()
  let spec = SessionSpec::new("follow-up task")
  spec.resume = true
  match
    pod_manifest(
      settings,
      "1a2b3c-abcdef",
      spec,
      GatewayKeySource::Inline("sk-secret-value"),
    ) {
    Ok(_) => fail("Kubernetes must refuse continuation (resume)")
    Err(error) =>
      check(
        error.contains("not supported by the Kubernetes launcher"),
        "unexpected error: " + error,
      )
  }
}

///|
test "argv: docker and kiri profiles differ in user namespace and security option, both take --user" {
  for profile in [RuntimeProfile::Docker, RuntimeProfile::Kiri] {
    let settings = LauncherSettings::new()
    settings.profile = profile
    settings.image = "limes:test"
    let spec = SessionSpec::new("task")
    let agent = local_agent_arguments(
      settings, "sess", "/w", "/h", "/h/sessions/sess", "/h/human/sess", "/h/ephemeral/sess",
      spec, "limes-sess", "sess", false,
    )
    check(
      !array_has(agent, "--userns=keep-id"),
      "docker/kiri must not pass keep-id",
    )
    check(
      array_has(agent, "no-new-privileges:true"),
      "docker/kiri colon security option",
    )
    check(!array_has(agent, "no-new-privileges"), "bare option is podman-only")
    check(array_has(agent, "--user"), "\{profile.as_str()} gets --user")
    check(array_has(agent, "1000:1000"), "the default user spec")
  }
  @debug.assert_eq(profile_supports_user(RuntimeProfile::Podman), true)
  @debug.assert_eq(profile_supports_user(RuntimeProfile::Docker), true)
  @debug.assert_eq(profile_supports_user(RuntimeProfile::Kiri), true)
}

///|
test "argv: kiri --user takes LIMES_LAUNCHER_USER, including 0:0 for a root image" {
  for user in ["1000:1000", "0:0"] {
    let settings = LauncherSettings::new()
    settings.profile = RuntimeProfile::Kiri
    settings.image = "limes:test"
    settings.user = user
    let agent = local_agent_arguments(
      settings,
      "sess",
      "/w",
      "/h",
      "/h/sessions/sess",
      "/h/human/sess",
      "/h/ephemeral/sess",
      SessionSpec::new("task"),
      "limes-sess",
      "sess",
      false,
    )
    let mut value = None
    for i in 1..<agent.length() {
      if agent[i - 1] == "--user" {
        value = Some(agent[i])
      }
    }
    @debug.assert_eq(value, Some(user))
    // The gateway still keeps the image user; only the agent gets --user.
    let audit = match audit_mount("/srv/home/audit/usage.jsonl", "linux") {
      Ok(mount) => mount
      Err(error) => fail(error)
    }
    let gateway = local_gateway_arguments(
      settings,
      "limes-sess-gateway",
      "limes-sess",
      SessionSpec::new("task"),
      "sess",
      "sess",
      audit,
      false,
    )
    check(!array_has(gateway, "--user"), "gateway keeps the image user")
  }
}

///|
test "argv: audit ledger mount maps default and custom host paths, gateway-only" {
  // Default ledger: parent directory mounted at /audit, container path /audit/usage.jsonl.
  let default = match audit_mount("/srv/home/audit/usage.jsonl", "linux") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(default.host_dir, "/srv/home/audit")
  @debug.assert_eq(default.host_file, "/srv/home/audit/usage.jsonl")
  @debug.assert_eq(default.container_file, "/audit/usage.jsonl")
  // A custom LIMES_AUDIT_FILE keeps its basename under /audit and mounts its directory.
  let custom = match audit_mount("/var/lib/limes-ledger/spend.jsonl", "linux") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(custom.host_dir, "/var/lib/limes-ledger")
  @debug.assert_eq(custom.container_file, "/audit/spend.jsonl")
  let custom_nested = match
    audit_mount("/var/lib/limes/audit/custom.jsonl", "linux") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(custom_nested.host_dir, "/var/lib/limes/audit")
  @debug.assert_eq(custom_nested.container_file, "/audit/custom.jsonl")
  // Absolute paths on Windows keep the drive prefix in the mount source.
  let windows = match audit_mount("C:\\limes\\audit\\usage.jsonl", "windows") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(windows.host_dir, "C:\\limes\\audit")
  @debug.assert_eq(windows.container_file, "/audit/usage.jsonl")
  // Refusals: relative, directory, filesystem root, dot components.
  for
    bad in [
      "relative/usage.jsonl", "/srv/audit/", "/", "/usage.jsonl", "/srv/..",
    ] {
    match audit_mount(bad, "linux") {
      Ok(_) => fail("audit_mount must refuse \{bad}")
      Err(error) => check(error.length() > 0, "refusal explains itself")
    }
  }
  // Gateway-only: the agent argv carries neither the mount nor LIMES_AUDIT_FILE.
  let settings = LauncherSettings::new()
  settings.image = "limes:test"
  let spec = SessionSpec::new("task")
  let agent = local_agent_arguments(
    settings, "sess", "/w", "/h", "/h/sessions/sess", "/h/human/sess", "/h/ephemeral/sess",
    spec, "limes-sess", "sess", false,
  )
  let gateway = local_gateway_arguments(
    settings, "limes-sess-gateway", "limes-sess", spec, "sess", "sess", custom, false,
  )
  check(
    array_has(gateway, "/var/lib/limes-ledger:/audit"),
    "custom audit dir mounted rw at /audit",
  )
  check(
    array_has(gateway, "LIMES_AUDIT_FILE=/audit/spend.jsonl"),
    "gateway uses the custom ledger basename",
  )
  check(
    !array_has(agent, "/var/lib/limes-ledger:/audit"),
    "agent no audit mount",
  )
  check(!contains(agent.join(" "), "LIMES_AUDIT_FILE"), "agent no audit path")
}

///|
#cfg(not(platform="windows"))
test "paths and ownership: audit resolution, ancestor guard and root owner specs" {
  @debug.assert_eq(
    resolve_local_audit_file("/srv/home", None),
    "/srv/home/audit/usage.jsonl",
  )
  @debug.assert_eq(
    resolve_local_audit_file("/srv/home", Some("  ")),
    "/srv/home/audit/usage.jsonl",
  )
  @debug.assert_eq(
    resolve_local_audit_file("/srv/home", Some(" /var/ledger/usage.jsonl ")),
    "/var/ledger/usage.jsonl",
  )
  match
    resolve_local_audit_path("/var/ledger/usage.jsonl", Some("/cwd"), "linux") {
    Ok(value) => @debug.assert_eq(value, "/var/ledger/usage.jsonl")
    Err(error) => fail(error)
  }
  match resolve_local_audit_path("ledger/usage.jsonl", Some("/cwd"), "linux") {
    Ok(value) => @debug.assert_eq(value, "/cwd/ledger/usage.jsonl")
    Err(error) => fail(error)
  }
  check(
    resolve_local_audit_path("ledger/usage.jsonl", None, "linux") is Err(_),
    "relative audit path needs a working directory",
  )
  check(
    resolve_local_audit_path("   ", Some("/cwd"), "linux") is Err(_),
    "empty audit path is refused",
  )
  // An audit directory equal to or above the console home would expose the home to the
  // gateway when mounted read-write at /audit.
  @debug.assert_eq(
    path_is_same_or_ancestor("/srv/home", "/srv/home", "linux"),
    true,
  )
  @debug.assert_eq(path_is_same_or_ancestor("/srv", "/srv/home", "linux"), true)
  @debug.assert_eq(path_is_same_or_ancestor("/", "/srv/home", "linux"), true)
  @debug.assert_eq(
    path_is_same_or_ancestor("/srv/home/audit", "/srv/home", "linux"),
    false,
  )
  @debug.assert_eq(
    path_is_same_or_ancestor("/srv/home", "/srv/home2", "linux"),
    false,
  )
  // Root-run consoles hand the agent dirs to LIMES_LAUNCHER_USER and the audit dir to
  // the image's default user (the gateway keeps the image user).
  @debug.assert_eq(root_ownership("1000:1000"), Ok(("1000:1000", "1000:1000")))
  @debug.assert_eq(root_ownership("0:0"), Ok(("0:0", "1000:1000")))
  @debug.assert_eq(root_ownership("2000:2000"), Ok(("2000:2000", "1000:1000")))
  check(
    root_ownership("--reference=/etc/passwd") is Err(_),
    "an option-looking user spec is refused",
  )
  check(root_ownership("  ") is Err(_), "a blank user spec is refused")
}

///|
test "paths: audit directory policy allows only <home>/audit or paths outside home" {
  // Allowed: <home>/audit and any subdirectory of it, or a directory outside the home.
  for
    allowed in [
      "/srv/home/audit", "/srv/home/audit/sub", "/srv/home/audit/a/b", "/var/lib/limes-audit",
      "/srv/home2",
    ] {
    @debug.assert_eq(audit_dir_allowed(allowed, "/srv/home", "linux"), true)
  }
  // Refused: the home itself, its ancestors, and every other subdirectory inside it
  // (mounting sessions/ephemeral/human/workspaces rw would expose console state).
  for
    refused in [
      "/srv/home", "/srv", "/", "/srv/home/sessions", "/srv/home/sessions/abc", "/srv/home/ephemeral",
      "/srv/home/human", "/srv/home/workspaces", "/srv/home/audit2",
    ] {
    @debug.assert_eq(audit_dir_allowed(refused, "/srv/home", "linux"), false)
  }
  // The rule is case-insensitive on Windows drive paths.
  @debug.assert_eq(
    audit_dir_allowed(
      "C:\\Limes\\home\\audit\\sub", "C:\\Limes\\home", "windows",
    ),
    true,
  )
  @debug.assert_eq(
    audit_dir_allowed("C:\\Limes\\home\\sessions", "C:\\Limes\\home", "windows"),
    false,
  )
}

///|
test "env: gateway entries only carry configured overrides and never reach the agent" {
  let settings = LauncherSettings::new()
  let unset = gateway_environment(
    settings,
    SessionSpec::new(""),
    EnvValue::Inherited,
    "sess",
  )
  @debug.assert_eq(unset.length(), 3)
  @debug.assert_eq(unset[0].name, "LIMES_API_KEY")
  @debug.assert_eq(unset[0].value, EnvValue::Inherited)
  @debug.assert_eq(unset[1].name, "LIMES_GATEWAY_LISTEN")
  @debug.assert_eq(unset[2].name, "LIMES_SESSION_ID")

  // Console-owned provider management: the gateway gets a lease flag and the console
  // service endpoint, never the provider key.
  settings.provider_lease = true
  settings.mcp_internal_url = Some("http://limes-console:18991")
  settings.mcp_internal_token = Some("service-token")
  let leased = gateway_environment(
    settings,
    SessionSpec::new("task"),
    EnvValue::Inherited,
    "sess",
  )
  @debug.assert_eq(
    leased.any(fn(entry) { entry.name == "LIMES_API_KEY" }),
    false,
  )
  check(
    leased.contains(Env::{
      name: "LIMES_PROVIDER_LEASE",
      value: EnvValue::Literal("1"),
    }),
    "provider lease flag",
  )
  check(
    leased.contains(Env::{
      name: "LIMES_CONSOLE_INTERNAL_URL",
      value: EnvValue::Literal("http://limes-console:18991"),
    }),
    "provider lease console URL",
  )
  check(
    leased.contains(Env::{
      name: "LIMES_CONSOLE_INTERNAL_TOKEN",
      value: EnvValue::Literal("service-token"),
    }),
    "provider lease service token",
  )
  settings.provider_lease = false
  settings.mcp_internal_url = None
  settings.mcp_internal_token = None

  settings.api_base = Some("http://magpie.edge.svc.cluster.local:8080/v1")
  settings.api_style = Some("anthropic")
  let spec = SessionSpec::new("task")
  spec.owner = Some("alice")
  let configured = gateway_environment(
    settings,
    spec,
    EnvValue::Secret("limes-credentials"),
    "sess",
  )
  check(
    configured.contains(Env::{
      name: "LIMES_API_BASE",
      value: EnvValue::Literal("http://magpie.edge.svc.cluster.local:8080/v1"),
    }),
    "configured api base",
  )
  check(
    configured.contains(Env::{
      name: "LIMES_API_STYLE",
      value: EnvValue::Literal("anthropic"),
    }),
    "configured api style",
  )
  check(
    configured.contains(Env::{
      name: "LIMES_LEDGER_OWNER",
      value: EnvValue::Literal("alice"),
    }),
    "owner attribution",
  )
  let rendered = podman_env_arguments(configured)
  check(rendered.contains("-e"), "podman -e")
  check(rendered.contains("LIMES_API_KEY"), "inherited key is name-only")
  check(
    !rendered.contains("LIMES_API_KEY=limes-credentials"),
    "an inherited/secret key must not be rendered as a value",
  )
  let agent_env = agent_environment(spec, "s-agent")
  let mut agent_text = ""
  for entry in agent_env {
    let (name, value) = entry
    agent_text = agent_text + name + "=" + value + ";"
  }
  check(!contains(agent_text, "LIMES_API_KEY"), "agent env no key")
  check(!contains(agent_text, "LIMES_LEDGER_OWNER"), "agent env no owner")
  check(!contains(agent_text, "LIMES_API_STYLE"), "agent env no style")
  check(
    contains(agent_text, "LIMES_API_BASE=http://127.0.0.1:18990/v1"),
    "agent loopback",
  )
  check(
    contains(agent_text, "LIMES_MCP_CATALOG=/state/mcp/catalogs/s-agent.json;"),
    "per-session catalog path: " + agent_text,
  )
  check(contains(agent_text, "LIMES_SKILLS=/skills;"), "skills mount env")
  check(contains(agent_text, "LIMES_ALLOW_SHELL=0"), "shell denied by default")
  check(contains(agent_text, "LIMES_ALLOW_FORGE=0"), "forge denied by default")
  let escalated = SessionSpec::new("escalated")
  escalated.grants.shell = true
  let escalated_env = agent_environment(escalated, "s-escalated")
  let mut escalated_text = ""
  for entry in escalated_env {
    let (name, value) = entry
    escalated_text = escalated_text + name + "=" + value + ";"
  }
  check(
    contains(escalated_text, "LIMES_ALLOW_SHELL=1"),
    "shell grant is explicit",
  )
}

///|
test "config: from_env maps aliases, profiles, new knobs and errors" {
  // No launcher: read-only default.
  let default = match config_from_env([("LIMES_CONSOLE_TOKEN", "t")]) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(default.backend, LauncherBackend::Disabled)
  @debug.assert_eq(default.profile, RuntimeProfile::Podman)
  @debug.assert_eq(default.command, "podman")
  @debug.assert_eq(default.user, "1000:1000")
  @debug.assert_eq(default.selinux, SelinuxMode::Auto)
  @debug.assert_eq(default.pull, PullPolicy::IfMissing)
  @debug.assert_eq(default.image, "limes:dev")
  @debug.assert_eq(default.api_base, None)
  @debug.assert_eq(default.api_style, None)

  // local alias with a key: profile from command basename.
  let local_cfg = match
    config_from_env([
      ("LIMES_LAUNCHER", "local"),
      ("LIMES_LAUNCHER_CMD", "/usr/bin/docker"),
      ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
      ("LIMES_LAUNCHER_USER", "2000:2000"),
      ("LIMES_LAUNCHER_SELINUX", "on"),
      ("LIMES_LAUNCHER_PULL", "always"),
    ]) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(local_cfg.backend, LauncherBackend::Local)
  @debug.assert_eq(local_cfg.profile, RuntimeProfile::Docker)
  @debug.assert_eq(local_cfg.user, "2000:2000")
  @debug.assert_eq(local_cfg.selinux, SelinuxMode::On)
  @debug.assert_eq(local_cfg.pull, PullPolicy::Always)
  @debug.assert_eq(local_cfg.provider_key_file, Some("/run/key"))

  // kiri/docker/podman aliases set profile and default command; k8s uses kubectl.
  for
    pair in [
      ("kiri", "kiri", RuntimeProfile::Kiri),
      ("docker", "docker", RuntimeProfile::Docker),
      ("podman", "podman", RuntimeProfile::Podman),
    ] {
    let (alias_name, command, profile) = pair
    let value = match
      config_from_env([
        ("LIMES_LAUNCHER", alias_name),
        ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
      ]) {
      Ok(value) => value
      Err(error) => fail(error)
    }
    @debug.assert_eq(value.backend, LauncherBackend::Local)
    @debug.assert_eq(value.command, command)
    @debug.assert_eq(value.profile, profile)
  }
  let k8s = match
    config_from_env([
      ("LIMES_LAUNCHER", "K8S"),
      ("LIMES_LAUNCHER_KEY_SECRET", "limes-credentials"),
      ("LIMES_LAUNCHER_NAMESPACE", "limes"),
      ("LIMES_LAUNCHER_PULL_POLICY", "Never"),
      ("LIMES_LAUNCHER_HUMAN_PVC", "limes-human"),
    ]) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(k8s.backend, LauncherBackend::K8s)
  @debug.assert_eq(k8s.command, "kubectl")
  @debug.assert_eq(k8s.key_secret, Some("limes-credentials"))
  @debug.assert_eq(k8s.kube_namespace, Some("limes"))
  @debug.assert_eq(k8s.image_pull_policy, "Never")
  @debug.assert_eq(k8s.human_pvc, Some("limes-human"))

  // socket is the single-host Engine API backend: no runtime CLI, explicit host-home.
  // `kiri-socket` remains its alias.
  for alias_name in ["socket", "kiri-socket"] {
    let socket_cfg = match
      config_from_env([
        ("LIMES_LAUNCHER", alias_name),
        ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
        ("LIMES_LAUNCHER_SOCKET", "/run/kiri/docker.sock"),
        ("LIMES_LAUNCHER_HOST_HOME", "/host/state"),
      ]) {
      Ok(value) => value
      Err(error) => fail(error)
    }
    @debug.assert_eq(socket_cfg.backend, LauncherBackend::Socket)
    @debug.assert_eq(socket_cfg.profile, RuntimeProfile::Kiri)
    @debug.assert_eq(socket_cfg.socket_path, Some("/run/kiri/docker.sock"))
    @debug.assert_eq(socket_cfg.host_home, Some("/host/state"))
  }
  match
    config_from_env([
      ("LIMES_LAUNCHER", "socket"),
      ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
    ]) {
    Err(error) =>
      check(
        error.contains("LIMES_LAUNCHER_HOST_HOME"),
        "socket mode names the missing host-home variable: \{error}",
      )
    Ok(_) => fail("socket without LIMES_LAUNCHER_HOST_HOME must fail")
  }
  match config_from_env([("LIMES_LAUNCHER", "socket")]) {
    Err(error) =>
      check(
        error.contains("LIMES_PROVIDER_KEY_FILE"),
        "socket mode still requires the key file: \{error}",
      )
    Ok(_) => fail("socket without a key must fail")
  }
  // LIMES_LAUNCHER_PROFILE selects the socket profile; all three are accepted and the
  // default stays kiri for backwards compatibility.
  for
    pair in [
      ("podman", RuntimeProfile::Podman),
      ("docker", RuntimeProfile::Docker),
      ("kiri", RuntimeProfile::Kiri),
    ] {
    let (profile_name, expected) = pair
    let profiled = match
      config_from_env([
        ("LIMES_LAUNCHER", "socket"),
        ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
        ("LIMES_LAUNCHER_HOST_HOME", "/host/state"),
        ("LIMES_LAUNCHER_PROFILE", profile_name),
      ]) {
      Ok(value) => value
      Err(error) => fail(error)
    }
    @debug.assert_eq(profiled.backend, LauncherBackend::Socket)
    @debug.assert_eq(profiled.profile, expected)
  }
  match
    config_from_env([
      ("LIMES_LAUNCHER", "socket"),
      ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
      ("LIMES_LAUNCHER_HOST_HOME", "/host/state"),
      ("LIMES_LAUNCHER_PROFILE", "lxc"),
    ]) {
    Err(error) =>
      check(
        error.contains("LIMES_LAUNCHER_PROFILE") && error.contains("lxc"),
        "invalid profile names the variable and value: \{error}",
      )
    Ok(_) => fail("invalid LIMES_LAUNCHER_PROFILE must fail")
  }
  // Explicit LIMES_LAUNCHER_PROFILE wins over the legacy local command derivation.
  let local_profiled = match
    config_from_env([
      ("LIMES_LAUNCHER", "local"),
      ("LIMES_LAUNCHER_CMD", "/usr/bin/docker"),
      ("LIMES_PROVIDER_KEY_FILE", "/run/key"),
      ("LIMES_LAUNCHER_PROFILE", "podman"),
    ]) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(local_profiled.backend, LauncherBackend::Local)
  @debug.assert_eq(local_profiled.command, "/usr/bin/docker")
  @debug.assert_eq(local_profiled.profile, RuntimeProfile::Podman)

  // Errors name the variable and do not echo a key.
  for
    bad in [
      [("LIMES_LAUNCHER", "nomad")],
      [("LIMES_LAUNCHER", "local")],
      [("LIMES_LAUNCHER", "k8s")],
      [("LIMES_CONSOLE_TOKEN", "t"), ("LIMES_LAUNCHER_API_STYLE", "OpenAI")],
      [("LIMES_LAUNCHER_USER", "1000 1000")],
      [("LIMES_LAUNCHER_SELINUX", "maybe")],
      [("LIMES_LAUNCHER_PULL", "sometimes")],
    ] {
    match config_from_env(bad) {
      Ok(_) => fail("expected a config error")
      Err(error) => check(error.length() > 0, "error must explain itself")
    }
  }
  match config_from_env([("LIMES_LAUNCHER", "local")]) {
    Err(error) =>
      check(
        error.contains("LIMES_PROVIDER_KEY_FILE"),
        "missing key error names the variable: \{error}",
      )
    Ok(_) => fail("local without a key must fail")
  }
  match config_from_env([("LIMES_LAUNCHER_API_STYLE", "OpenAI")]) {
    Err(error) => {
      check(error.contains("LIMES_LAUNCHER_API_STYLE"), "names variable")
      check(error.contains("OpenAI"), "quotes configured value")
      check(error.contains("anthropic"), "lists allowed values")
    }
    Ok(_) => fail("bad style must fail")
  }
}

///|
test "records: model endpoint redaction and legacy launch-record parsing" {
  let settings = LauncherSettings::new()
  settings.api_base = Some("https://user:secret-password@api.example/v1")
  settings.api_style = Some("openai")
  let endpoint = model_endpoint_from_settings(settings)
  @debug.assert_eq(endpoint.api_base, Some("https://api.example/v1"))
  @debug.assert_eq(endpoint.api_style, Some("openai"))
  let text = endpoint.to_json().stringify()
  check(!text.contains("secret-password"), "userinfo redacted")
  check(!text.contains("user:"), "userinfo redacted")
  @debug.assert_eq(
    public_endpoint_base("http://magpie.limes.svc.cluster.local:8080/v1"),
    "http://magpie.limes.svc.cluster.local:8080/v1",
  )
  @debug.assert_eq(
    public_endpoint_base("magpie.limes.svc.cluster.local:8080/v1"),
    "magpie.limes.svc.cluster.local:8080/v1",
  )
  @debug.assert_eq(
    public_endpoint_base("https://user@host/v1"),
    "https://host/v1",
  )
  let unset = model_endpoint_from_settings(LauncherSettings::new())
  @debug.assert_eq(unset.api_base, None)
  let unset_json = unset.to_json().stringify()
  check(unset_json.contains("\"api_base\":null"), "null api_base serialized")
  check(unset_json.contains("\"api_style\":null"), "null api_style serialized")

  let legacy = match
    parse_launch_record(
      "{\"ts\":1,\"session\":\"1a2b3c-abcdef\",\"backend\":\"k8s\",\"task\":\"old\",\"containers\":[\"limes-1a2b3c-abcdef\"],\"owner\":\"alice\"}",
    ) {
    Some(value) => value
    None => fail("legacy record should parse")
  }
  @debug.assert_eq(legacy.owner, Some("alice"))
  @debug.assert_eq(legacy.model_endpoint, None)
  @debug.assert_eq(legacy.human_claim, None)
  @debug.assert_eq(legacy.stopped_at, None)
  @debug.assert_eq(legacy.runtime, None)
  let legacy_line = legacy.to_json().stringify()
  check(!legacy_line.contains("model_endpoint"), "absent endpoint is omitted")
  check(!legacy_line.contains("human_claim"), "absent claim omitted")
  check(!legacy_line.contains("stopped_at"), "absent stop omitted")
  check(!legacy_line.contains("runtime"), "absent runtime omitted")
  // runtime is in-memory only: even when set on the struct it is never serialized.
  let with_runtime = LaunchRecord::{
    ts: 1,
    session: "rt-1",
    backend: "local",
    task: "t",
    containers: ["limes-rt-1"],
    owner: None,
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: Some("kiri"),
    request_id: None,
    project_id: None,
  }
  check(
    !with_runtime.to_json_string().contains("runtime"),
    "runtime omitted from line",
  )
  check(
    !with_runtime.to_json().stringify().contains("runtime"),
    "runtime omitted from JSON",
  )
  let parsed_runtime = match
    parse_launch_record(
      "{\"ts\":1,\"session\":\"rt-1\",\"backend\":\"local\",\"task\":\"t\",\"containers\":[\"limes-rt-1\"],\"runtime\":\"kiri\"}",
    ) {
    Some(value) => value
    None => fail("runtime-bearing record should still parse")
  }
  @debug.assert_eq(parsed_runtime.runtime, Some("kiri"))

  let full = LaunchRecord::{
    ts: 1796971891,
    session: "stop-check",
    backend: "k8s",
    task: "stop me",
    containers: ["limes-stop-check"],
    owner: Some("alice"),
    model_endpoint: Some(ModelEndpoint::{
      api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1"),
      api_style: Some("anthropic"),
    }),
    human_claim: Some("limes-human"),
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
  let roundtrip = match parse_launch_record(full.to_json().stringify()) {
    Some(value) => value
    None => fail("roundtrip record should parse")
  }
  @debug.assert_eq(roundtrip, full)
  check(parse_launch_record("not json") is None, "torn line is skipped")
  check(
    parse_launch_record("{\"ts\":1,\"session\":\"x\",\"backend\":\"k8s\"}")
    is None,
    "missing required fields is skipped",
  )
}

///|
test "k8s names: deterministic DNS-1123 Pod names and label values" {
  check_pod_name("1796971891-a37583", "limes-1796971891-a37583")
  check_pod_name("Nightly_Run 7", "limes-nightly-run-7")
  check_pod_name("Nightly_Run 7", "limes-nightly-run-7")
  let long_a = "a".repeat(128)
  let long_b = "a".repeat(127) + "b"
  check_pod_name(
    long_a, "limes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-57fc415d",
  )
  check_pod_name(
    long_b, "limes-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-57fc3e5d",
  )
  let label_a = match session_label_value(long_a) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(
    label_a, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-57fc415d",
  )
  check(label_a.length() <= 63, "label value is capped")
  check(valid_dns1123_label(label_a), "label value is DNS-1123")
  check(pod_name("../escape") is Err(_), "invalid id refused")
  check(pod_name("") is Err(_), "empty id refused")
  check(valid_dns1123_label("limes-abc"), "valid label")
  check(!valid_dns1123_label("Limes-abc"), "uppercase is not a DNS label")
  check(!valid_dns1123_label("-limes"), "leading dash is not a label")
  check(!valid_dns1123_label("limes-"), "trailing dash is not a label")
  check(valid_dns1123_subdomain("limes-credentials"), "valid subdomain")
  check(valid_dns1123_subdomain("a.b-c"), "dotted subdomain")
  check(!valid_dns1123_subdomain("a..b"), "empty label in subdomain")
  check(!valid_dns1123_subdomain("UPPER"), "uppercase subdomain")
}

///|
fn manifest_settings() -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::K8s
  settings.image = "limes:test"
  settings.provider_key_file = Some("/run/key")
  settings
}

///|
test "k8s manifest: Pod shape, agent command, key only on the gateway, no env leak" {
  let settings = manifest_settings()
  let spec = SessionSpec::{
    task: "tidy the build",
    session: None,
    workspace: None,
    model: Some("test-model"),
    max_cost_usd: None,
    owner: Some("alice"),
    session_token: "",
    grants: SessionGrants::new(),
    request_id: None,
    project_id: None,
    resume: false,
  }
  let manifest = match
    pod_manifest(
      settings,
      "1a2b3c-abcdef",
      spec,
      GatewayKeySource::Inline("sk-secret-value"),
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(json_path_string(manifest, ["apiVersion"]), Some("v1"))
  @debug.assert_eq(json_path_string(manifest, ["kind"]), Some("Pod"))
  let pod = match pod_name("1a2b3c-abcdef") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(json_path_string(manifest, ["metadata", "name"]), Some(pod))
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", app_name_label]),
    Some("limes"),
  )
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", managed_by_label]),
    Some("console"),
  )
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", session_label]),
    Some("1a2b3c-abcdef"),
  )
  let spec_json = match json_get(manifest, "spec") {
    Some(value) => value
    None => fail("no spec")
  }
  @debug.assert_eq(
    json_path_string(spec_json, ["restartPolicy"]),
    Some("Never"),
  )
  @debug.assert_eq(
    json_path_bool(spec_json, ["shareProcessNamespace"]),
    Some(false),
  )
  @debug.assert_eq(
    json_path_bool(spec_json, ["automountServiceAccountToken"]),
    Some(false),
  )
  @debug.assert_eq(
    json_path_string(spec_json, ["securityContext", "seccompProfile", "type"]),
    Some("RuntimeDefault"),
  )
  let containers = match json_path(spec_json, ["containers"]) {
    Some(value) => json_array(value)
    None => fail("no containers")
  }
  let list = match containers {
    Some(value) => value
    None => fail("no containers array")
  }
  @debug.assert_eq(list.length(), 2)
  let agent = list[0]
  let gateway = list[1]
  @debug.assert_eq(json_get_string(agent, "name"), Some("agent"))
  @debug.assert_eq(json_get_string(gateway, "name"), Some("gateway"))
  @debug.assert_eq(json_get_string(agent, "image"), Some("limes:test"))
  @debug.assert_eq(
    json_get_string(agent, "imagePullPolicy"),
    Some("IfNotPresent"),
  )
  let command = match json_get(agent, "command") {
    Some(value) => json_array(value)
    None => fail("no command")
  }
  let command = match command {
    Some(value) => value
    None => fail("no command array")
  }
  @debug.assert_eq(command.length(), 5)
  @debug.assert_eq(json_string(command[0]), Some(agent_entrypoint))
  @debug.assert_eq(json_string(command[1]), Some("run"))
  @debug.assert_eq(json_string(command[2]), Some("--session"))
  @debug.assert_eq(json_string(command[3]), Some("1a2b3c-abcdef"))
  @debug.assert_eq(json_string(command[4]), Some("tidy the build"))
  @debug.assert_eq(
    json_get_string(gateway, "command"),
    None, // command is an array; helper only reads strings
  )
  let gateway_command = match json_get(gateway, "command") {
    Some(value) => json_array(value)
    None => fail("no gateway command")
  }
  let gateway_command = match gateway_command {
    Some(value) => value
    None => fail("no gateway command array")
  }
  @debug.assert_eq(json_string(gateway_command[0]), Some(gateway_entrypoint))

  @debug.assert_eq(env_value(agent, "LIMES_HOME"), Some("/state"))
  @debug.assert_eq(env_value(agent, "LIMES_WORKDIR"), Some("/work"))
  @debug.assert_eq(env_value(agent, "LIMES_EPHEMERAL"), Some("1"))
  @debug.assert_eq(env_value(agent, "LIMES_HUMAN_DIR"), Some("/human"))
  @debug.assert_eq(env_value(agent, "LIMES_MODEL"), Some("test-model"))
  @debug.assert_eq(
    env_value(agent, "LIMES_DONE_FILE"),
    Some("/session/agent.done"),
  )
  @debug.assert_eq(
    env_value(agent, "LIMES_API_BASE"),
    Some("http://127.0.0.1:18990/v1"),
  )
  @debug.assert_eq(env_value(agent, "LIMES_API_KEY"), None)
  @debug.assert_eq(env_value(agent, "LIMES_LEDGER_OWNER"), None)
  @debug.assert_eq(env_value(agent, "LIMES_API_STYLE"), None)
  @debug.assert_eq(env_value(gateway, "LIMES_API_KEY"), Some("sk-secret-value"))
  @debug.assert_eq(
    env_value(gateway, "LIMES_GATEWAY_LISTEN"),
    Some("127.0.0.1:18990"),
  )
  @debug.assert_eq(env_value(gateway, "LIMES_LEDGER_OWNER"), Some("alice"))
  @debug.assert_eq(
    env_value(gateway, "LIMES_GATEWAY_EXIT_FILE"),
    Some("/session/agent.done"),
  )
  @debug.assert_eq(
    env_value(gateway, "LIMES_AUDIT_FILE"),
    Some("/audit/usage.jsonl"),
  )
  @debug.assert_eq(env_value(gateway, "LIMES_API_BASE"), None)
  @debug.assert_eq(env_value(gateway, "LIMES_API_STYLE"), None)
  let rendered = manifest.stringify()
  check(!rendered.contains("LIMES_LAUNCHER_API_BASE"), "no invented endpoint")
  // Only the gateway container carries the key: split by container position is
  // covered by the per-container env assertions above.
  let agent_text = agent.stringify()
  check(
    !agent_text.contains("sk-secret-value"),
    "key never in the agent container",
  )
  check(!agent_text.contains("LIMES_API_KEY"), "agent has no key variable")

  // Secret reference wins over an inline value and never contains key material.
  let secret_manifest = match
    pod_manifest(
      settings,
      "1a2b3c-abcdef",
      spec,
      GatewayKeySource::Secret("limes-credentials"),
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let secret_gateway = match
    json_path(secret_manifest, ["spec", "containers"]) {
    Some(value) => json_array(value)
    None => None
  }
  let secret_gateway = match secret_gateway {
    Some(items) => items[1]
    None => fail("no gateway")
  }
  let key_entry = match json_path(secret_gateway, ["env"]) {
    Some(value) => json_array(value)
    None => fail("no env")
  }
  let key_entry = match key_entry {
    Some(items) => {
      let mut found : Json? = None
      for item in items {
        if json_get_string(item, "name") == Some("LIMES_API_KEY") {
          found = Some(item)
        }
      }
      match found {
        Some(item) => item
        None => fail("no key entry")
      }
    }
    None => fail("no env")
  }
  @debug.assert_eq(
    json_path_string(key_entry, ["valueFrom", "secretKeyRef", "name"]),
    Some("limes-credentials"),
  )
  @debug.assert_eq(
    json_path_string(key_entry, ["valueFrom", "secretKeyRef", "key"]),
    Some("provider-key"),
  )
  check(json_get(key_entry, "value") is None, "no inline value for a Secret")
}

///|
test "k8s manifest: claims, human PVC, API override and hardening" {
  let settings = manifest_settings()
  settings.state_pvc = Some("session-records")
  settings.audit_pvc = Some("usage-ledger")
  settings.human_pvc = Some("limes-human")
  settings.skills_config_map = Some("limes-skills")
  settings.mcp_config_map = Some("limes-mcp")
  settings.api_base = Some("http://magpie.limes.svc.cluster.local:8080/v1")
  settings.api_style = Some("anthropic")
  let spec = SessionSpec::new("talk to me")
  let manifest = match
    pod_manifest(
      settings,
      "1a2b3c-abcdef",
      spec,
      GatewayKeySource::Secret("limes-credentials"),
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let volumes = match json_path(manifest, ["spec", "volumes"]) {
    Some(value) => json_array(value)
    None => None
  }
  let volumes = match volumes {
    Some(items) => items
    None => fail("no volumes")
  }
  @debug.assert_eq(
    json_path_string(find_volume(volumes, "state"), [
      "persistentVolumeClaim", "claimName",
    ]),
    Some("session-records"),
  )
  @debug.assert_eq(
    json_path_string(find_volume(volumes, "audit"), [
      "persistentVolumeClaim", "claimName",
    ]),
    Some("usage-ledger"),
  )
  @debug.assert_eq(
    json_path_string(find_volume(volumes, "human"), [
      "persistentVolumeClaim", "claimName",
    ]),
    Some("limes-human"),
  )
  @debug.assert_eq(
    json_path_string(find_volume(volumes, "skills"), ["configMap", "name"]),
    Some("limes-skills"),
  )
  @debug.assert_eq(
    json_path_string(find_volume(volumes, "mcp"), ["configMap", "name"]),
    Some("limes-mcp"),
  )
  let containers = match json_path(manifest, ["spec", "containers"]) {
    Some(value) => json_array(value)
    None => fail("no containers")
  }
  let containers = match containers {
    Some(items) => items
    None => fail("no containers array")
  }
  let agent = containers[0]
  let gateway = containers[1]
  let agent_mounts = match json_get(agent, "volumeMounts") {
    Some(value) => json_array(value)
    None => fail("no agent mounts")
  }
  let agent_mounts = match agent_mounts {
    Some(items) => items
    None => fail("no agent mounts array")
  }
  let mut human_mount : Json? = None
  for mount in agent_mounts {
    if json_get_string(mount, "name") == Some("human") {
      human_mount = Some(mount)
    }
  }
  let human_mount = match human_mount {
    Some(value) => value
    None => fail("no human mount")
  }
  @debug.assert_eq(json_get_string(human_mount, "mountPath"), Some("/human"))
  @debug.assert_eq(
    json_bool(
      match json_get(human_mount, "readOnly") {
        Some(v) => v
        None => Json::null()
      },
    ),
    Some(true),
  )
  @debug.assert_eq(
    json_get_string(human_mount, "subPath"),
    Some("1a2b3c-abcdef"),
  )
  // Gateway mounts never include workspace, state or human.
  let gateway_mounts = match json_get(gateway, "volumeMounts") {
    Some(value) => json_array(value)
    None => None
  }
  let gateway_mounts = match gateway_mounts {
    Some(items) => items
    None => fail("no gateway mounts")
  }
  for mount in gateway_mounts {
    let name = json_get_string(mount, "name")
    check(name != Some("workspace"), "gateway must not mount workspace")
    check(name != Some("state"), "gateway must not mount state")
    check(name != Some("human"), "gateway must not mount human")
  }
  // Hardening on both containers.
  for container in [agent, gateway] {
    let security = match json_get(container, "securityContext") {
      Some(value) => value
      None => fail("no securityContext")
    }
    @debug.assert_eq(
      json_path_bool(security, ["readOnlyRootFilesystem"]),
      Some(true),
    )
    @debug.assert_eq(
      json_path_bool(security, ["allowPrivilegeEscalation"]),
      Some(false),
    )
    @debug.assert_eq(json_path_string(security, ["capabilities", "drop"]), None)
    @debug.assert_eq(
      json_path_string(security, ["seccompProfile", "type"]),
      Some("RuntimeDefault"),
    )
    let drop = match json_path(security, ["capabilities", "drop"]) {
      Some(value) => json_array(value)
      None => None
    }
    match drop {
      Some(items) => {
        @debug.assert_eq(items.length(), 1)
        @debug.assert_eq(json_string(items[0]), Some("ALL"))
      }
      None => fail("capabilities.drop missing")
    }
  }
  // API override reaches only the gateway.
  check(env_has(gateway, "LIMES_API_BASE"), "gateway api base")
  check(env_has(gateway, "LIMES_API_STYLE"), "gateway api style")
  check(!env_has(agent, "LIMES_API_STYLE"), "agent has no style")
  check(!env_has(agent, "magpie"), "agent has no provider host")
  @debug.assert_eq(
    env_value(agent, "LIMES_API_BASE"),
    Some("http://127.0.0.1:18990/v1"),
  )
}

///|
test "diagnostics: failed containers reported, healthy states ignored, only status copied" {
  let pod = parse_json(
    "{\"metadata\":{\"name\":\"limes-1a2b3c-abcdef\",\"labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/managed-by\":\"console\",\"limes/session\":\"1a2b3c-abcdef\"}},\"spec\":{\"containers\":[{\"name\":\"gateway\",\"env\":[{\"name\":\"LIMES_API_KEY\",\"value\":\"sk-spec-secret-never-shown\"}]}]},\"status\":{\"phase\":\"Failed\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":1,\"reason\":\"Error\",\"message\":\"agent died\"}}},{\"name\":\"gateway\",\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\",\"message\":\"back-off\"}}},{\"name\":\"sidecar\",\"state\":{\"waiting\":{\"reason\":\"Error\",\"message\":\"ignored\"}}}]}}",
  )
  let diagnostics = match diagnostics_from_pod(pod) {
    Some(value) => value
    None => fail("a Failed Pod is a failure")
  }
  @debug.assert_eq(diagnostics.phase, Some("Failed"))
  @debug.assert_eq(diagnostics.exit_code, None)
  @debug.assert_eq(diagnostics.containers.length(), 2)
  @debug.assert_eq(diagnostics.containers[0].name, "agent")
  @debug.assert_eq(diagnostics.containers[0].state, "terminated")
  @debug.assert_eq(diagnostics.containers[0].reason, Some("Error"))
  @debug.assert_eq(diagnostics.containers[0].exit_code, Some(1))
  @debug.assert_eq(diagnostics.containers[0].message, Some("agent died"))
  @debug.assert_eq(diagnostics.containers[1].name, "gateway")
  @debug.assert_eq(diagnostics.containers[1].state, "waiting")
  @debug.assert_eq(diagnostics.containers[1].reason, Some("CrashLoopBackOff"))
  @debug.assert_eq(diagnostics.containers[1].exit_code, None)
  let serialized = diagnostics.to_json().stringify()
  for
    forbidden in [
      "sk-spec-secret-never-shown", "LIMES_API_KEY", "secretKeyRef", "limes-credentials",
      "sidecar", "\"spec\"",
    ] {
    check(
      !serialized.contains(forbidden),
      "diagnostics leaked \{forbidden}: \{serialized}",
    )
  }

  // Healthy / startup states are not failures.
  let healthy = parse_json(
    "{\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"running\":{}}},{\"name\":\"gateway\",\"state\":{\"running\":{}}}]}}",
  )
  check(diagnostics_from_pod(healthy) is None, "running is healthy")
  let succeeded = parse_json(
    "{\"status\":{\"phase\":\"Succeeded\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":0,\"reason\":\"Completed\"}}}]}}",
  )
  check(diagnostics_from_pod(succeeded) is None, "succeeded is healthy")
  let creating = parse_json(
    "{\"status\":{\"phase\":\"Pending\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"waiting\":{\"reason\":\"ContainerCreating\"}}},{\"name\":\"gateway\",\"state\":{\"waiting\":{\"reason\":\"PodInitializing\"}}}]}}",
  )
  check(
    diagnostics_from_pod(creating) is None,
    "ordinary startup waiting is not failure",
  )
  let crashing = parse_json(
    "{\"status\":{\"phase\":\"Pending\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\",\"message\":\"back-off\"}}}]}}",
  )
  let crashing = match diagnostics_from_pod(crashing) {
    Some(value) => value
    None => fail("CrashLoopBackOff is a failure while Pending")
  }
  @debug.assert_eq(crashing.phase, Some("Pending"))
  @debug.assert_eq(crashing.containers[0].reason, Some("CrashLoopBackOff"))
  let bare_failed = parse_json("{\"status\":{\"phase\":\"Failed\"}}")
  let bare_failed = match diagnostics_from_pod(bare_failed) {
    Some(value) => value
    None => fail("Failed Pod with no statuses is a failure")
  }
  @debug.assert_eq(bare_failed.containers.length(), 0)
  for
    terminated in [
      "{\"exitCode\":1,\"reason\":\"Error\"}", "{\"exitCode\":137,\"reason\":\"OOMKilled\",\"message\":\"memory limit\"}",
      "{\"exitCode\":0,\"reason\":\"Error\"}",
    ] {
    let pod = parse_json(
      "{\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":\{terminated}}}]}}",
    )
    check(diagnostics_from_pod(pod) is Some(_), "terminated error is a failure")
  }
}

///|
test "diagnostics: pod events scoped, sorted, bounded and truncated" {
  let pod = "limes-1a2b3c-abcdef"
  let mut items = ""
  for index in 0..<12 {
    let padded = if index < 10 {
      "0" + index.to_string()
    } else {
      index.to_string()
    }
    items = items +
      "{\"type\":\"Warning\",\"reason\":\"Reason\{index}\",\"message\":\"message \{index}\",\"lastTimestamp\":\"2026-12-15T06:\{padded}:00Z\",\"involvedObject\":{\"kind\":\"Pod\",\"name\":\"\{pod}\"}},"
  }
  items = items +
    "{\"type\":\"Warning\",\"reason\":\"Other\",\"message\":\"another Pod event\",\"lastTimestamp\":\"2026-12-15T07:00:00Z\",\"involvedObject\":{\"kind\":\"Pod\",\"name\":\"limes-other\"}},"
  items = items +
    "{\"type\":\"Normal\",\"reason\":\"Scheduled\",\"message\":\"node event\",\"involvedObject\":{\"kind\":\"Node\",\"name\":\"node-1\"}}"
  let events = parse_pod_events(parse_json("{\"items\":[\{items}]}"), pod)
  @debug.assert_eq(events.length(), diagnostic_events_limit)
  @debug.assert_eq(events[0].reason, "Reason2")
  @debug.assert_eq(events[events.length() - 1].reason, "Reason11")
  for event in events {
    @debug.assert_eq(event.event_type, "Warning")
    check(
      !event.message.contains("another Pod"),
      "another Pod's event filtered",
    )
    check(event.reason != "Scheduled", "node event filtered")
  }
  let bare = parse_pod_events(
    parse_json(
      "[{\"type\":\"Normal\",\"reason\":\"Pulled\",\"message\":\"image pulled\"}]",
    ),
    pod,
  )
  @debug.assert_eq(bare.length(), 1)
  @debug.assert_eq(bare[0].reason, "Pulled")
  let long = "x".repeat(diagnostic_message_limit + 100)
  let bounded = parse_pod_events(
    parse_json(
      "[{\"type\":\"Warning\",\"reason\":\"Long\",\"message\":\"\{long}\"}]",
    ),
    pod,
  )
  check(
    bounded[0].message.length() <= diagnostic_message_limit + 1,
    "message bounded",
  )
  check(bounded[0].message.has_suffix("…"), "ellipsis when cut")
}

///|
test "inspect: parses array/object, labels and state; missing labels stay absent" {
  let info = match
    parse_inspect(
      "[{\"Id\":\"abc123\",\"State\":{\"Running\":false,\"ExitCode\":7},\"Config\":{\"Labels\":{\"limes/managed-by\":\"console\",\"limes/session\":\"s1\"}}}]",
    ) {
    Some(value) => value
    None => fail("inspect array should parse")
  }
  @debug.assert_eq(info.id, Some("abc123"))
  @debug.assert_eq(info.running, Some(false))
  @debug.assert_eq(info.exit_code, Some(7))
  @debug.assert_eq(info.labels.get("limes/managed-by"), Some("console"))
  @debug.assert_eq(info.labels.get("limes/session"), Some("s1"))
  let object = match
    parse_inspect(
      "{\"Id\":\"x\",\"State\":{\"Running\":true},\"Labels\":{\"a\":\"b\"}}",
    ) {
    Some(value) => value
    None => fail("inspect object should parse")
  }
  @debug.assert_eq(object.id, Some("x"))
  @debug.assert_eq(object.running, Some(true))
  @debug.assert_eq(object.labels.get("a"), Some("b"))
  @debug.assert_eq(object.exit_code, None)
  let old = match
    parse_inspect("{\"Id\":\"old\",\"State\":{\"Running\":false}}") {
    Some(value) => value
    None => fail("inspect without labels should parse")
  }
  @debug.assert_eq(old.labels.length(), 0)
  check(
    parse_inspect("true") is None,
    "plain booleans are not full inspect JSON",
  )
  check(parse_inspect("not json") is None, "invalid JSON is not inspect")
}
