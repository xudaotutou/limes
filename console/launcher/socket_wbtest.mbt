///|
/// Offline lifecycle tests for the socket launcher: an injected Docker Engine API
/// exchange captures every request, so these tests prove the mount/key/label rules,
/// the create/start/cleanup sequence, profile handling and soft stop without a daemon.

///|
fn socket_test_settings(root : String) -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Socket
  settings.profile = RuntimeProfile::Kiri
  settings.image = "limes:test"
  settings.provider_key_file = Some(join_path(root, "provider.key"))
  settings.host_home = Some("/host/state")
  settings.socket_path = Some("/var/run/docker.sock")
  settings.user = "1000:1000"
  settings.selinux = SelinuxMode::Off
  settings.pull = PullPolicy::IfMissing
  settings
}

///|
test "socket: host path mapping and curl response parsing" {
  @debug.assert_eq(
    socket_map_host_path("/state/sessions/a", "/state", "/host/state"),
    Ok("/host/state/sessions/a"),
  )
  @debug.assert_eq(
    socket_map_host_path("/state", "/state", "/host/state"),
    Ok("/host/state"),
  )
  @debug.assert_eq(
    socket_map_host_path("/other", "/state", "/host/state") is Err(_),
    true,
  )
  @debug.assert_eq(socket_percent_encode("repo/name:tag"), "repo%2Fname%3Atag")
  let parsed = match socket_parse_curl_output("{\"Id\":\"abc\"}\n201") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(parsed.status, 201)
  @debug.assert_eq(parsed.body, "{\"Id\":\"abc\"}")
  let parsed_empty = match socket_parse_curl_output("\n204") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(parsed_empty.status, 204)
  @debug.assert_eq(parsed_empty.body, "")
  let model_body = "{\"Config\":{\"Env\":[\"PATH=/bin\",\"LIMES_MODEL=zai/glm-5.3\",\"LIMES_HOME=/state\"]}}"
  @debug.assert_eq(
    socket_model_from_agent_json(model_body),
    Some("zai/glm-5.3"),
  )
  @debug.assert_eq(
    socket_model_from_agent_json("{\"Config\":{\"Env\":[\"PATH=/bin\"]}}"),
    None,
  )
  @debug.assert_eq(socket_model_from_agent_json("not json"), None)
}

///|
/// Windows skip: `@fs.realpath` canonicalizes to backslash paths while
/// `socket_map_host_path` compares against `home_real + "/"`, so start cannot map the
/// state paths on Windows without changing product code.
#cfg(not(platform="windows"))
async test "socket: start creates two labelled containers with key only in gateway" {
  let root = temp_root("limes-socket-start")
  let key = "sk-socket-test-secret"
  @fs.write_text(join_path(root, "provider.key"), key)
  let settings = socket_test_settings(root)
  settings.network = Some("limes-console-net")
  settings.mcp_internal_url = Some("http://limes-console:18991")
  settings.mcp_internal_token = Some("service-token")
  let seed_dir = join_path(
    join_path(join_path(root, "state"), "workspaces"),
    "socket-test-1",
  )
  let _ = @fs.mkdir(seed_dir, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let _ = @fs.write_text(join_path(seed_dir, "seed.txt"), "seed") catch {
    _ => ()
  }
  let requests : Array[SocketRequest] = []
  let exchange = async fn(
    request : SocketRequest,
  ) -> Result[SocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(SocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      if request.path.has_prefix("/images/") {
        return Ok(SocketResponse::{ status: 200, body: "{}", })
      }
      if request.path.contains("/containers/") {
        return Ok(SocketResponse::{
          status: 404,
          body: "{\"message\":\"no such container\"}",
        })
      }
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") {
      if request.path.contains("gateway") {
        return Ok(SocketResponse::{
          status: 201,
          body: "{\"Id\":\"gateway-id\"}",
        })
      }
      return Ok(SocketResponse::{ status: 201, body: "{\"Id\":\"agent-id\"}", })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(SocketResponse::{ status: 204, body: "", })
    }
    Ok(SocketResponse::{ status: 500, body: "unexpected", })
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let spec = SessionSpec::new("a socket-launched task")
  spec.session = Some("socket-test-1")
  spec.project_id = Some("prj_" + "a".repeat(24))
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  @debug.assert_eq(handle.backend, "local")
  @debug.assert_eq(handle.runtime, Some("kiri"))
  @debug.assert_eq(handle.containers.length(), 2)
  @debug.assert_eq(requests.length(), 7)
  let mut saw_agent_create = false
  let mut saw_gateway_create = false
  for request in requests {
    if request.verb == "POST" &&
      request.path.contains("/containers/create?name=") {
      let request_body = match request.body {
        Some(value) => value
        None => fail("create request has no body")
      }
      if request.path.contains("gateway") {
        saw_gateway_create = true
        check(
          request_body.contains(key),
          "gateway env carries the provider key",
        )
        check(
          request_body.contains("/audit"),
          "gateway mounts the audit directory",
        )
        check(
          !request_body.contains(":/state"),
          "gateway never mounts console state",
        )
        check(
          request_body.contains("container:limes-socket-test-1"),
          "gateway joins the agent network namespace",
        )
        check(
          request_body.contains(
            "LIMES_CONSOLE_INTERNAL_URL=http://limes-console:18991",
          ),
          "gateway gets the internal console URL",
        )
        check(
          request_body.contains("LIMES_MCP_SESSION_TOKEN="),
          "gateway gets a per-session capability token",
        )
        check(
          request_body.contains("LIMES_SESSION_ID=socket-test-1"),
          "gateway gets the session id",
        )
      } else {
        saw_agent_create = true
        check(
          !request_body.contains(key),
          "agent body never contains the provider key",
        )
        check(
          !request_body.contains("LIMES_API_KEY"),
          "agent env has no key variable",
        )
        check(
          !request_body.contains("/audit"),
          "agent never mounts the audit directory",
        )
        check(
          request_body.contains("/host/state:/state:ro"),
          "state is mounted read-only",
        )
        check(
          request_body.contains(
            "/host/state/sessions/socket-test-1:/state/sessions/socket-test-1",
          ),
          "session dir is the writable state mount",
        )
        check(
          request_body.contains("/host/state/workspaces/socket-test-1:/work:ro"),
          "workspace is a read-only seed",
        )
        check(
          request_body.contains("/host/state/skills:/skills:ro"),
          "home/skills is mounted read-only at /skills",
        )
        check(
          request_body.contains("LIMES_SKILLS=/skills"),
          "agent gets LIMES_SKILLS=/skills",
        )
        check(
          request_body.contains(
            "\"Cmd\":[\"run\",\"--session\",\"socket-test-1\",\"a socket-launched task\"]",
          ),
          "a new session never passes --resume: " + request_body,
        )
        check(
          request_body.contains("app.kubernetes.io/name"),
          "agent has ownership labels",
        )
        check(
          request_body.contains("\"NetworkMode\":\"limes-console-net\""),
          "agent joins the shared console network",
        )
        check(
          request_body.contains("LIMES_MCP_SESSION_TOKEN="),
          "agent gets the per-session capability token",
        )
      }
    }
  }
  check(saw_agent_create, "agent create request seen")
  check(saw_gateway_create, "gateway create request seen")
  let workdir = join_path(
    join_path(join_path(root, "state"), "ephemeral"),
    "socket-test-1/work",
  )
  check(@fs.exists(workdir), "ephemeral workdir exists before the agent starts")
  check(
    (@fs.read_text(join_path(workdir, "seed.txt")) catch { _ => "" }) == "seed",
    "workspace seed was copied into the ephemeral workdir",
  )
  let state_home = join_path(root, "state")
  let rows = db_launch_lines(state_home)
  let mut found_launch = false
  for row in rows {
    if row.contains("\"session\":\"socket-test-1\"") {
      found_launch = true
      check(
        row.contains("\"project_id\":\"prj_" + "a".repeat(24) + "\""),
        "launch row carries project_id: " + row,
      )
    }
  }
  check(found_launch, "launch row appended to console.db")
  check(
    !@fs.exists(join_path(state_home, "launches.jsonl")),
    "no legacy launches.jsonl written",
  )
  @fs.remove(join_path(root, "provider.key")) catch {
    _ => ()
  }
  match launcher.stop(handle) {
    _ => ()
  }
  cleanup(root)
}

///|
async test "socket: status reads inspect and stop validates labels then deletes by ID" {
  let root = temp_root("limes-socket-stop")
  let settings = socket_test_settings(root)
  let label_value = match session_label_value("socket-test-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let inspect_running = "{\"Id\":\"agent-full-id\",\"State\":{\"Running\":true,\"ExitCode\":0},\"Config\":{\"Labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/session\":\"" +
    label_value +
    "\",\"limes/managed-by\":\"console\"}}}"
  let inspect_gateway = "{\"Id\":\"gateway-full-id\",\"State\":{\"Running\":true,\"ExitCode\":0},\"Config\":{\"Labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/session\":\"" +
    label_value +
    "\",\"limes/managed-by\":\"console\"}}}"
  let requests : Array[SocketRequest] = []
  let exchange = async fn(
    request : SocketRequest,
  ) -> Result[SocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(SocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      if request.path.contains("gateway") {
        return Ok(SocketResponse::{ status: 200, body: inspect_gateway, })
      }
      return Ok(SocketResponse::{ status: 200, body: inspect_running, })
    }
    if request.verb == "DELETE" {
      return Ok(SocketResponse::{ status: 204, body: "", })
    }
    Ok(SocketResponse::{ status: 500, body: "unexpected", })
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let handle = SessionHandle::{
    session: "socket-test-1",
    backend: backend_local,
    containers: ["limes-socket-test-1", "limes-socket-test-1-gateway"],
    runtime: Some("kiri"),
  }
  match launcher.status(handle) {
    Ok(SessionStatus::Running) => ()
    Ok(_) => fail("expected Running")
    Err(error) => fail("status failed: \{error}")
  }
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("stop failed: \{error}")
  }
  let deletes : Array[String] = []
  for request in requests {
    if request.verb == "DELETE" {
      check(
        request.path.contains("?force=1"),
        "delete targets by verified ID with force",
      )
      deletes.push(request.path)
    }
  }
  @debug.assert_eq(deletes.length(), 2)
  check(deletes[0].contains("gateway-full-id"), "gateway removed first")
  check(deletes[1].contains("agent-full-id"), "agent removed second")
  cleanup(root)
}

///|
async test "socket: rootful/rootless keep-id matrix for agent and gateway (non-1000 user)" {
  let root = temp_root("limes-socket-userns")
  let settings = socket_test_settings(root)
  settings.user = "2001:2002"
  let spec = SessionSpec::new("a socket-launched task")
  for
    profile in [
      RuntimeProfile::Podman,
      RuntimeProfile::Docker,
      RuntimeProfile::Kiri,
    ] {
    settings.profile = profile
    for console_is_root in [true, false] {
      // Only rootless Podman maps the host user with keep-id; rootful Podman rejects it,
      // and Docker/Kiri never use it.
      let keep_id = profile is RuntimeProfile::Podman && !console_is_root
      let agent = socket_agent_create_body(
        settings, "userns-1", spec, "/host/state", "/host/state/workspaces/userns-1",
        "/host/state/human/userns-1", "/host/state/sessions/userns-1", "/host/state/ephemeral/userns-1",
        "limes-userns-1", false, keep_id,
      ).stringify()
      let gateway = socket_gateway_create_body(
        settings, spec, "sk-matrix-secret", "limes-userns-1", "agent-name", "/host/state/audit",
        "/audit/usage.jsonl", false, keep_id,
      ).stringify()
      let case = "\{profile.as_str()} console_is_root=\{console_is_root}"
      check(
        agent.contains("\"UsernsMode\":\"keep-id\"") == keep_id,
        "agent keep-id expectation for \{case}",
      )
      // The agent keeps the configured non-1000 user; rootful Podman still runs it as
      // settings.user and simply omits keep-id.
      check(
        agent.contains("\"User\":\"2001:2002\""),
        "agent keeps the configured non-1000 user for \{case}",
      )
      // The gateway follows the same keep-id rule so rootless Podman maps it to the host
      // user and it can write the host-owned /audit ledger. Rootful Podman omits it too.
      check(
        gateway.contains("\"UsernsMode\":\"keep-id\"") == keep_id,
        "gateway keep-id expectation for \{case}",
      )
      check(
        !gateway.contains("\"User\":"),
        "gateway keeps the image default user (no User override) for \{case}",
      )
    }
  }
  cleanup(root)
}

///|
/// Windows skip: `@fs.realpath` canonicalizes to backslash paths while
/// `socket_map_host_path` compares against `home_real + "/"` (same product limitation).
#cfg(not(platform="windows"))
async test "socket: start accepts kiri, docker and podman profiles" {
  let root = temp_root("limes-socket-profiles")
  @fs.write_text(join_path(root, "provider.key"), "sk-socket-profile-secret")
  let settings = socket_test_settings(root)
  settings.pull = PullPolicy::Never
  let requests : Array[SocketRequest] = []
  let exchange = async fn(
    request : SocketRequest,
  ) -> Result[SocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(SocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      return Ok(SocketResponse::{ status: 404, body: "{}", })
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") {
      if request.path.contains("gateway") {
        return Ok(SocketResponse::{
          status: 201,
          body: "{\"Id\":\"gateway-id\"}",
        })
      }
      return Ok(SocketResponse::{ status: 201, body: "{\"Id\":\"agent-id\"}", })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(SocketResponse::{ status: 204, body: "", })
    }
    Ok(SocketResponse::{ status: 404, body: "not found", })
  }
  // `start` computes keep-id from the profile and whether this console process is root:
  // Podman is keep-id only for a rootless console; rootful Podman, Docker and Kiri omit it.
  let console_is_root = host_is_root()
  for
    profile in [
      RuntimeProfile::Podman,
      RuntimeProfile::Docker,
      RuntimeProfile::Kiri,
    ] {
    let expect_keep_id = profile is RuntimeProfile::Podman && !console_is_root
    settings.profile = profile
    let launcher = SocketLauncher::with_exchange(
      settings,
      join_path(root, "state"),
      join_path(join_path(root, "state"), "audit/usage.jsonl"),
      exchange,
    )
    let spec = SessionSpec::new("profile task")
    spec.session = Some("profile-" + profile.as_str())
    let start = requests.length()
    let handle = match launcher.start(spec) {
      Ok(value) => value
      Err(error) => fail("start with \{profile.as_str()} failed: \{error}")
    }
    @debug.assert_eq(handle.runtime, Some(profile.as_str()))
    let mut saw_agent = false
    let mut saw_gateway = false
    for i in start..<requests.length() {
      let request = requests[i]
      if request.verb == "POST" &&
        request.path.has_prefix("/containers/create?name=") {
        let body = match request.body {
          Some(value) => value
          None => fail("create request has no body")
        }
        let case = "\{profile.as_str()} (console_is_root=\{console_is_root})"
        if request.path.contains("gateway") {
          saw_gateway = true
          check(
            body.contains("\"UsernsMode\":\"keep-id\"") == expect_keep_id,
            "gateway keep-id expectation for \{case}",
          )
        } else {
          saw_agent = true
          check(
            body.contains("\"UsernsMode\":\"keep-id\"") == expect_keep_id,
            "agent keep-id expectation for \{case}",
          )
        }
      }
    }
    check(saw_agent, "agent create seen")
    check(saw_gateway, "gateway create seen")
  }
  cleanup(root)
}

///|
async test "socket: soft stop POSTs kill?signal=SIGUSR1 and maps accepted/lost statuses" {
  let root = temp_root("limes-socket-soft-stop")
  let settings = socket_test_settings(root)
  let requests : Array[SocketRequest] = []
  let statuses : Array[Int32] = [204]
  let exchange = async fn(
    request : SocketRequest,
  ) -> Result[SocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(SocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    Ok(SocketResponse::{
      status: statuses[0],
      body: "{\"message\":\"container is not running\"}",
    })
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let handle = SessionHandle::{
    session: "socket-soft-stop",
    backend: backend_local,
    containers: ["limes-socket-soft-stop", "limes-socket-soft-stop-gateway"],
    runtime: Some("kiri"),
  }
  // 204, 200 and 304 all mean the signal was accepted (or the container had exited).
  for accepted in [204, 200, 304] {
    statuses[0] = accepted
    match launcher.soft_stop(handle) {
      Ok(_) => ()
      Err(error) => fail("soft stop \{accepted} should be accepted: \{error}")
    }
  }
  @debug.assert_eq(requests.length(), 3)
  for request in requests {
    @debug.assert_eq(request.verb, "POST")
    @debug.assert_eq(
      request.path,
      "/containers/limes-socket-soft-stop/kill?signal=SIGUSR1",
    )
    @debug.assert_eq(request.body, None)
  }
  // 404/409 mean no running agent container: a clear conflict that points at DELETE.
  for rejected in [404, 409] {
    statuses[0] = rejected
    match launcher.soft_stop(handle) {
      Ok(_) => fail("soft stop \{rejected} must be an error")
      Err(error) => {
        check(error.contains("not running"), "names the stopped container")
        check(
          error.contains("DELETE /api/sessions/socket-soft-stop"),
          "points at DELETE for the whole session",
        )
        check(
          error.contains("Docker API returned \{rejected}"),
          "names the HTTP status",
        )
        check(
          error.contains("container is not running"),
          "includes the Engine API detail",
        )
      }
    }
  }
  // An unexpected API failure is not mistaken for a stopped container.
  statuses[0] = 500
  match launcher.soft_stop(handle) {
    Ok(_) => fail("soft stop 500 must be an error")
    Err(error) => {
      check(error.contains("could not send SIGUSR1"), "names the signal")
      check(error.contains("500"), "names the HTTP status")
    }
  }
  // A handle with no agent container cannot be signalled.
  let no_agent = SessionHandle::{
    session: "socket-soft-stop",
    backend: backend_local,
    containers: [],
    runtime: Some("kiri"),
  }
  match launcher.soft_stop(no_agent) {
    Ok(_) => fail("soft stop without a container must fail")
    Err(error) => check(error.contains("no agent container"), "explains why")
  }
  cleanup(root)
}

///|
/// A minimal fake Engine API exchange for start/ownership tests: no image pull, no
/// existing containers, successful create/start with fixed IDs.
#cfg(not(platform="windows"))
async fn socket_create_exchange(
  request : SocketRequest,
) -> Result[SocketResponse, String] {
  let _ = @async.sleep(0)
  if request.verb == "GET" {
    return Ok(SocketResponse::{ status: 404, body: "{}", })
  }
  if request.verb == "POST" &&
    request.path.has_prefix("/containers/create?name=") {
    if request.path.contains("gateway") {
      return Ok(SocketResponse::{
        status: 201,
        body: "{\"Id\":\"gateway-id\"}",
      })
    }
    return Ok(SocketResponse::{ status: 201, body: "{\"Id\":\"agent-id\"}", })
  }
  if request.verb == "POST" && request.path.has_suffix("/start") {
    return Ok(SocketResponse::{ status: 204, body: "", })
  }
  Ok(SocketResponse::{ status: 404, body: "not found", })
}

///|
#cfg(not(platform="windows"))
async test "socket: a root start hands the seeded ephemeral tree to the agent user" {
  let root = temp_root("limes-socket-ownership")
  @fs.write_text(join_path(root, "provider.key"), "sk-socket-owner-secret")
  let settings = socket_test_settings(root)
  settings.pull = PullPolicy::Never
  settings.user = "2000:2000"
  let session = "socket-owner"
  let seed_dir = join_path(
    join_path(join_path(root, "state"), "workspaces"),
    session,
  )
  let nested = join_path(seed_dir, "src")
  @fs.mkdir(nested, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  @fs.write_text(join_path(seed_dir, "seed.txt"), "seed")
  @fs.write_text(join_path(nested, "nested.txt"), "nested")
  let exchange = async fn(request : SocketRequest) {
    socket_create_exchange(request)
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let spec = SessionSpec::new("ownership task")
  spec.session = Some(session)
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let state = @fs.realpath(join_path(root, "state")) catch {
    _ => join_path(root, "state")
  }
  let ephemeral = join_path(join_path(state, "ephemeral"), session)
  let work = join_path(ephemeral, "work")
  let src = join_path(work, "src")
  check(@fs.exists(join_path(src, "nested.txt")), "nested seed file copied")
  if host_is_root() {
    // The seed is created by the root console, so the recursive handoff must reach the
    // work tree as well as its top directory; the agent (2000:2000) then owns its copy.
    @debug.assert_eq(stat_owner(ephemeral), Some("2000:2000"))
    @debug.assert_eq(stat_owner(work), Some("2000:2000"))
    @debug.assert_eq(stat_owner(join_path(work, "seed.txt")), Some("2000:2000"))
    @debug.assert_eq(stat_owner(src), Some("2000:2000"))
    @debug.assert_eq(
      stat_owner(join_path(src, "nested.txt")),
      Some("2000:2000"),
    )
  }
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "socket: the recursive ownership handoff never follows symlinks out of ephemeral" {
  let root = temp_root("limes-socket-chown-links")
  @fs.write_text(join_path(root, "provider.key"), "sk-socket-link-secret")
  let settings = socket_test_settings(root)
  settings.pull = PullPolicy::Never
  settings.user = "2000:2000"
  let session = "socket-links"
  let outside = join_path(root, "outside-target.txt")
  @fs.write_text(outside, "do not chown me")
  let before = stat_owner(outside)
  // Pre-create ephemeral/<session>/work so seeding skips it, and plant a symlink where an
  // agent on a previous run could have created one.
  let work = join_path(
    join_path(join_path(root, "state"), "ephemeral"),
    session,
  )
  @fs.mkdir(work, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  @fs.symlink(target=outside, join_path(work, "link-to-outside"))
  let exchange = async fn(request : SocketRequest) {
    socket_create_exchange(request)
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let spec = SessionSpec::new("symlink task")
  spec.session = Some(session)
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  // chown -R -h changes the link itself, never its target outside the ephemeral tree.
  @debug.assert_eq(stat_owner(outside), before)
  cleanup(root)
}

///|
/// Windows skip: `@fs.realpath` canonicalizes to backslash paths while
/// `socket_map_host_path` compares against `home_real + "/"` (same product limitation).
#cfg(not(platform="windows"))
async test "socket: continuation keeps grants, model, spend ceiling and project id" {
  let root = temp_root("limes-socket-continue")
  @fs.write_text(join_path(root, "provider.key"), "sk-socket-continue-secret")
  let settings = socket_test_settings(root)
  settings.pull = PullPolicy::Never
  let session = "socket-cont-1"
  let project_id = "prj_" + "c".repeat(24)
  let grants_json = @json.Json::object({
    "tools": @json.Json::boolean(true),
    "shell": @json.Json::boolean(true),
    "forge": @json.Json::boolean(true),
    "fsRead": @json.Json::boolean(true),
    "fsWrite": @json.Json::boolean(true),
    "network": @json.Json::boolean(true),
    "subagents": @json.Json::boolean(true),
  }).stringify()
  let labels = @json.Json::object({
    "app.kubernetes.io/name": @json.Json::string("limes"),
    "limes/session": @json.Json::string(session),
    "limes/managed-by": @json.Json::string("console"),
  })
  let inspect = fn(id : String) {
    @json.Json::object({
      "Id": @json.Json::string(id),
      "Config": @json.Json::object({
        "Env": @json.Json::array([
          @json.Json::string("PATH=/bin"),
          @json.Json::string("LIMES_MODEL=zai/glm-5.3"),
          @json.Json::string("LIMES_MAX_COST=1.5"),
          @json.Json::string("LIMES_TOOL_GRANTS=" + grants_json),
        ]),
        "Labels": labels,
      }),
      "State": @json.Json::object({ "Running": @json.Json::boolean(false) }),
    }).stringify()
  }
  let agent_inspect = inspect("agent-id")
  let gateway_inspect = inspect("gateway-id")
  let requests : Array[SocketRequest] = []
  let mut removed = false
  let exchange = async fn(request : SocketRequest) {
    let _ = @async.sleep(0)
    requests.push(SocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      if request.path.has_prefix("/images/") {
        return Ok(SocketResponse::{ status: 200, body: "{}", })
      }
      if request.path.contains("/containers/") {
        if removed {
          return Ok(SocketResponse::{ status: 404, body: "{}", })
        }
        if request.path.contains("agent-cont") {
          return Ok(SocketResponse::{ status: 200, body: agent_inspect, })
        }
        if request.path.contains("gateway-cont") {
          return Ok(SocketResponse::{ status: 200, body: gateway_inspect, })
        }
        return Ok(SocketResponse::{ status: 404, body: "{}", })
      }
    }
    if request.verb == "DELETE" {
      removed = true
      return Ok(SocketResponse::{ status: 204, body: "", })
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") {
      if request.path.contains("gateway") {
        return Ok(SocketResponse::{
          status: 201,
          body: "{\"Id\":\"gateway-id\"}",
        })
      }
      return Ok(SocketResponse::{ status: 201, body: "{\"Id\":\"agent-id\"}", })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(SocketResponse::{ status: 204, body: "", })
    }
    Ok(SocketResponse::{ status: 404, body: "not found", })
  }
  let launcher = SocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let handle = SessionHandle::{
    session,
    backend: "local",
    containers: ["agent-cont", "gateway-cont"],
    runtime: Some("kiri"),
  }
  match
    launcher.continue_session(
      handle,
      "a follow-up task",
      Some("person"),
      project_id=Some(project_id),
    ) {
    Ok(_) => ()
    Err(error) => fail("continuation failed: \{error}")
  }
  let mut agent_create = ""
  for request in requests {
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") &&
      !request.path.contains("gateway") {
      match request.body {
        Some(body) => agent_create = body
        None => ()
      }
    }
  }
  check(
    agent_create.contains("LIMES_MODEL=zai/glm-5.3"),
    "continuation keeps the previous model",
  )
  check(
    agent_create.contains(
      "\"Cmd\":[\"run\",\"--session\",\"socket-cont-1\",\"--resume\",\"a follow-up task\"]",
    ),
    "person-triggered continuation passes --resume with the new task: " +
    agent_create,
  )
  check(
    agent_create.contains("LIMES_ALLOW_SHELL=1"),
    "continuation keeps the shell grant (does not silently become tool-first)",
  )
  check(
    agent_create.contains("LIMES_MAX_COST=1.5"),
    "continuation keeps the spend ceiling",
  )
  check(
    agent_create.contains("\\\"shell\\\":true") &&
    agent_create.contains("\\\"fsWrite\\\":true") &&
    agent_create.contains("\\\"forge\\\":true") &&
    agent_create.contains("\\\"subagents\\\":true"),
    "continuation keeps the full grant set: " + agent_create,
  )
  let state_home = join_path(root, "state")
  let rows = db_launch_lines(state_home)
  let mut carried = false
  for row in rows {
    if row.contains("\"session\":\"" + session + "\"") &&
      row.contains("\"project_id\":\"" + project_id + "\"") {
      carried = true
    }
  }
  check(carried, "continuation launch row keeps project_id")
  // Older containers without LIMES_TOOL_GRANTS fall back to the individual flags.
  let fallback_body = @json.Json::object({
    "Config": @json.Json::object({
      "Env": @json.Json::array([
        @json.Json::string("LIMES_ALLOW_SHELL=1"),
        @json.Json::string("LIMES_ALLOW_FORGE=1"),
        @json.Json::string("LIMES_ALLOW_NETWORK=0"),
      ]),
    }),
  }).stringify()
  let fallback = socket_grants_from_agent_json(fallback_body)
  check(fallback.shell, "fallback recovers shell")
  check(fallback.forge, "fallback recovers forge")
  check(fallback.fs_write, "fallback sets fs_write with shell")
  check(!fallback.network, "fallback keeps network off")
  @fs.remove(join_path(root, "provider.key")) catch {
    _ => ()
  }
  cleanup(root)
}
