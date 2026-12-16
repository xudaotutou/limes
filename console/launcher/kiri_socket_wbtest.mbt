///|
/// Offline lifecycle tests for the Kiri socket backend: an injected Docker API
/// exchange captures every request, so these tests prove the mount/key/label rules
/// and the create/start/cleanup sequence without a daemon.

///|
fn kiri_test_settings(root : String) -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::KiriSocket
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
test "kiri socket: host path mapping and curl response parsing" {
  @debug.assert_eq(
    kiri_map_host_path("/state/sessions/a", "/state", "/host/state"),
    Ok("/host/state/sessions/a"),
  )
  @debug.assert_eq(
    kiri_map_host_path("/state", "/state", "/host/state"),
    Ok("/host/state"),
  )
  @debug.assert_eq(
    kiri_map_host_path("/other", "/state", "/host/state") is Err(_),
    true,
  )
  @debug.assert_eq(kiri_percent_encode("repo/name:tag"), "repo%2Fname%3Atag")
  let parsed = match kiri_parse_curl_output("{\"Id\":\"abc\"}\n201") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(parsed.status, 201)
  @debug.assert_eq(parsed.body, "{\"Id\":\"abc\"}")
  let parsed_empty = match kiri_parse_curl_output("\n204") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(parsed_empty.status, 204)
  @debug.assert_eq(parsed_empty.body, "")
  let model_body = "{\"Config\":{\"Env\":[\"PATH=/bin\",\"LIMES_MODEL=zai/glm-5.3\",\"LIMES_HOME=/state\"]}}"
  @debug.assert_eq(kiri_model_from_agent_json(model_body), Some("zai/glm-5.3"))
  @debug.assert_eq(
    kiri_model_from_agent_json("{\"Config\":{\"Env\":[\"PATH=/bin\"]}}"),
    None,
  )
  @debug.assert_eq(kiri_model_from_agent_json("not json"), None)
}

///|
async test "kiri socket: start creates two labelled containers with key only in gateway" {
  let root = temp_root("limes-kiri-start")
  let key = "sk-kiri-test-secret"
  @fs.write_text(join_path(root, "provider.key"), key)
  let settings = kiri_test_settings(root)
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
  let requests : Array[KiriSocketRequest] = []
  let exchange = async fn(
    request : KiriSocketRequest,
  ) -> Result[KiriSocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(KiriSocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      if request.path.has_prefix("/images/") {
        return Ok(KiriSocketResponse::{ status: 200, body: "{}", })
      }
      if request.path.contains("/containers/") {
        return Ok(KiriSocketResponse::{
          status: 404,
          body: "{\"message\":\"no such container\"}",
        })
      }
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") {
      if request.path.contains("gateway") {
        return Ok(KiriSocketResponse::{
          status: 201,
          body: "{\"Id\":\"gateway-id\"}",
        })
      }
      return Ok(KiriSocketResponse::{
        status: 201,
        body: "{\"Id\":\"agent-id\"}",
      })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(KiriSocketResponse::{ status: 204, body: "", })
    }
    Ok(KiriSocketResponse::{ status: 500, body: "unexpected", })
  }
  let launcher = KiriSocketLauncher::with_exchange(
    settings,
    join_path(root, "state"),
    join_path(join_path(root, "state"), "audit/usage.jsonl"),
    exchange,
  )
  let spec = SessionSpec::new("a socket-launched task")
  spec.session = Some("socket-test-1")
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
  let launches = @fs.read_text(
    join_path(join_path(root, "state"), "launches.jsonl"),
  ) catch {
    _ => fail("launch record should exist")
  }
  check(
    launches.contains("\"session\":\"socket-test-1\""),
    "launch record appended",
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
async test "kiri socket: status reads inspect and stop validates labels then deletes by ID" {
  let root = temp_root("limes-kiri-stop")
  let settings = kiri_test_settings(root)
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
  let requests : Array[KiriSocketRequest] = []
  let exchange = async fn(
    request : KiriSocketRequest,
  ) -> Result[KiriSocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(KiriSocketRequest::{
      verb: request.verb,
      path: request.path,
      body: request.body,
    })
    if request.verb == "GET" {
      if request.path.contains("gateway") {
        return Ok(KiriSocketResponse::{ status: 200, body: inspect_gateway, })
      }
      return Ok(KiriSocketResponse::{ status: 200, body: inspect_running, })
    }
    if request.verb == "DELETE" {
      return Ok(KiriSocketResponse::{ status: 204, body: "", })
    }
    Ok(KiriSocketResponse::{ status: 500, body: "unexpected", })
  }
  let launcher = KiriSocketLauncher::with_exchange(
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
