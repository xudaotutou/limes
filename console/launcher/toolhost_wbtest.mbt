///|
/// Whitebox tests for the console-managed local toolhost: pure create/argv/label builders
/// and the full Engine API / local-CLI lifecycle against injected fakes (no daemon).
/// Covers idempotent start, replacing an owned container, refusing a foreign one, the
/// missing-image soft failure, external override and unsupported backends.

///|
fn toolhost_test_settings() -> LauncherSettings {
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Socket
  settings.profile = RuntimeProfile::Kiri
  settings.image = "limes:test"
  settings.host_home = Some("/host/state")
  settings.socket_path = Some("/var/run/docker.sock")
  settings.selinux = SelinuxMode::Off
  settings.network = Some("limes-console-net")
  settings
}

///|
fn toolhost_env_map(pairs : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in pairs {
    map.set(pair.0, pair.1)
  }
  map
}

///|
#cfg(not(platform="windows"))
fn toolhost_inspect_body(
  labels : Array[(String, String)],
  running : Bool,
  exit_code : Int32,
  image~ : String = "limes-toolhost:dev",
  network~ : String = "limes-console-net",
  id~ : String = "toolhost-id",
  user~ : String = "1000:1000",
  state_source~ : String = "/host/state/tools/state",
  include_state_mount~ : Bool = true,
  include_state_env~ : Bool = true,
  include_user~ : Bool = true,
) -> String {
  let label_fields : Map[String, Json] = Map([])
  for pair in labels {
    label_fields.set(pair.0, @json.Json::string(pair.1))
  }
  let env : Array[Json] = []
  if include_state_env {
    env.push(@json.Json::string("LIMES_TOOLHOST_STATE=/state/idempotency.json"))
  }
  let mounts : Array[Json] = []
  if include_state_mount {
    mounts.push(
      @json.Json::object({
        "Type": @json.Json::string("bind"),
        "Source": @json.Json::string(state_source),
        "Destination": @json.Json::string("/state"),
        "RW": @json.Json::boolean(true),
      }),
    )
  }
  let config : Map[String, Json] = {
    "Image": @json.Json::string(image),
    "Labels": @json.Json::object(label_fields),
    "Env": @json.Json::array(env),
  }
  if include_user {
    config["User"] = @json.Json::string(user)
  }
  @json.Json::object({
    "Id": @json.Json::string(id),
    "Config": @json.Json::object(config),
    "Mounts": @json.Json::array(mounts),
    "HostConfig": @json.Json::object({
      "NetworkMode": @json.Json::string(network),
    }),
    "State": @json.Json::object({
      "Running": @json.Json::boolean(running),
      "ExitCode": @json.Json::number(exit_code.to_double()),
    }),
  }).stringify()
}

///|
/// `stat -c <format>` for the state-directory ownership/mode assertions (Linux).
#cfg(not(platform="windows"))
async fn toolhost_stat(path : String, format : String) -> String {
  match run_program("stat", ["-c", format, path], filtered_env(), None, None) {
    Ok(output) if output.exit_code == 0 => output.stdout.trim().to_owned()
    _ => ""
  }
}

///|
fn toolhost_index_of(values : Array[String], needle : String) -> Int32 {
  for i in 0..<values.length() {
    if values[i] == needle {
      return i
    }
  }
  -1
}

///|
fn toolhost_has(values : Array[String], needle : String) -> Bool {
  toolhost_index_of(values, needle) >= 0
}

///|
test "toolhost: labels and pure builders pin name, network, bind, command and no host port" {
  @debug.assert_eq(toolhost_container_name, "limes-toolhost")
  @debug.assert_eq(managed_toolhost_url, "http://limes-toolhost:19876")
  @debug.assert_eq(default_toolhost_image, "limes-toolhost:dev")
  let labels = toolhost_labels()
  @debug.assert_eq(labels.length(), 3)
  let map = toolhost_env_map(labels)
  @debug.assert_eq(map.get("app.kubernetes.io/name"), Some("limes"))
  @debug.assert_eq(map.get("limes/console-role"), Some("toolhost"))
  @debug.assert_eq(map.get("limes/console-managed-by"), Some("limes-console"))
  @debug.assert_eq(toolhost_labels_owned(map), true)
  @debug.assert_eq(toolhost_labels_owned(Map([])), false)
  let foreign = toolhost_env_map([
    ("app.kubernetes.io/name", "limes"),
    ("limes/console-role", "toolhost"),
    ("limes/console-managed-by", "someone-else"),
  ])
  @debug.assert_eq(toolhost_labels_owned(foreign), false)

  let settings = toolhost_test_settings()
  let args = toolhost_local_run_arguments(
    settings, "/host/state/tools/active", "/host/state/tools/state", "limes-toolhost:test",
    "limes-console-net", false, false,
  )
  @debug.assert_eq(args[0], "run")
  check(toolhost_has(args, "--name"), "name flag")
  check(toolhost_has(args, "limes-toolhost"), "container name")
  check(toolhost_has(args, "--network"), "network flag")
  check(toolhost_has(args, "limes-console-net"), "network value")
  check(toolhost_has(args, "--read-only"), "read-only rootfs")
  check(toolhost_has(args, "/tmp:rw,size=64m"), "tmpfs")
  check(
    array_has(args, "/host/state/tools/active:/tools:ro"),
    "tools mounted read-only",
  )
  check(
    array_has(args, "/host/state/tools/state:/state"),
    "durable state mounted read-write at /state",
  )
  check(!toolhost_has(args, "/host/state/tools/state:/state:ro"), "state is rw")
  check(
    array_has(args, "LIMES_TOOLHOST_STATE=/state/idempotency.json"),
    "state env names the durable idempotency file",
  )
  check(toolhost_index_of(args, "--user") > 0, "--user flag")
  check(array_has(args, "1000:1000"), "toolhost runs as the launcher user")
  check(!toolhost_has(args, "--userns=keep-id"), "docker/kiri omit userns")
  let args_keep = toolhost_local_run_arguments(
    settings, "/host/state/tools/active", "/host/state/tools/state", "limes-toolhost:test",
    "limes-console-net", false, true,
  )
  check(
    toolhost_has(args_keep, "--userns=keep-id"),
    "rootless podman local argv uses keep-id",
  )
  check(!toolhost_has(args, "-p"), "no host port is published")
  check(!toolhost_has(args, "--publish"), "no host port is published")
  check(toolhost_has(args, "limes-toolhost:test"), "image")
  // The image entrypoint is the toolhost; the command is fixed.
  let image_index = toolhost_index_of(args, "limes-toolhost:test")
  check(image_index >= 0, "image present")
  @debug.assert_eq(args[image_index + 1:], toolhost_command_args)
  @debug.assert_eq(toolhost_command_args, [
    "serve", "--tools-dir", "/tools", "--listen", "0.0.0.0:19876",
  ])

  let body = toolhost_create_body(
    settings, "/host/state/tools/active", "/host/state/tools/state", "limes-toolhost:test",
    "limes-console-net", false, false,
  )
  let text = body.stringify()
  check(text.contains("\"Image\":\"limes-toolhost:test\""), text)
  check(
    text.contains("\"User\":\"1000:1000\""),
    "toolhost runs as user: " + text,
  )
  check(
    text.contains(
      "\"Cmd\":[\"serve\",\"--tools-dir\",\"/tools\",\"--listen\",\"0.0.0.0:19876\"]",
    ),
    text,
  )
  check(
    text.contains("\"Env\":[\"LIMES_TOOLHOST_STATE=/state/idempotency.json\"]"),
    "state env in create body: " + text,
  )
  check(text.contains("\"NetworkMode\":\"limes-console-net\""), text)
  check(text.contains("\"ReadonlyRootfs\":true"), text)
  check(
    text.contains("\"/host/state/tools/active:/tools:ro\""),
    "tools bind in create body: " + text,
  )
  check(
    text.contains("\"/host/state/tools/state:/state\""),
    "durable state bind in create body: " + text,
  )
  check(!text.contains("tools/state:/state:ro"), "state bind is rw")
  check(!text.contains("\"UsernsMode\""), "docker/kiri omit UsernsMode")
  check(text.contains("\"limes/console-role\":\"toolhost\""), text)
  check(text.contains("\"limes/console-managed-by\":\"limes-console\""), text)
  check(!text.contains("PortBindings"), "no host port in create body")
  check(!text.contains("LIMES_API_KEY"), "toolhost body carries no key")
  let body_keep = toolhost_create_body(
    settings, "/host/state/tools/active", "/host/state/tools/state", "limes-toolhost:test",
    "limes-console-net", false, true,
  ).stringify()
  check(
    body_keep.contains("\"UsernsMode\":\"keep-id\""),
    "rootless podman create body uses UsernsMode keep-id",
  )
}

///|
async test "toolhost: unsupported backends and external override never touch a container" {
  // Disabled launcher.
  let disabled = LauncherSettings::new()
  disabled.backend = LauncherBackend::Disabled
  match toolhost_status(disabled) {
    Ok(status) => {
      @debug.assert_eq(status.mode, "managed")
      @debug.assert_eq(status.status, "unsupported")
    }
    Err(error) => fail("status on disabled must be a soft status: " + error)
  }
  // K8s is out of scope.
  let k8s = LauncherSettings::new()
  k8s.backend = LauncherBackend::K8s
  match toolhost_start(k8s, "/tmp/x", "limes-toolhost:dev", None) {
    Ok(status) => {
      @debug.assert_eq(status.status, "unsupported")
      check(status.detail.contains("k8s"), status.detail)
    }
    Err(error) => fail("start on k8s must be a soft status: " + error)
  }
  // External override: start/restart report mode=external and never start a container.
  let settings = toolhost_test_settings()
  match
    toolhost_start(
      settings,
      "/tmp/toolhost-external",
      "limes-toolhost:test",
      Some(" http://127.0.0.1:19877/ "),
    ) {
    Ok(status) => {
      @debug.assert_eq(status.mode, "external")
      @debug.assert_eq(status.status, "external")
      @debug.assert_eq(status.url, "http://127.0.0.1:19877")
      @debug.assert_eq(status.image, "limes-toolhost:test")
    }
    Err(error) => fail("external start must not fail: " + error)
  }
  match
    toolhost_restart(
      settings,
      "/tmp/toolhost-external",
      "limes-toolhost:dev",
      Some("http://toolhost.local:19876"),
    ) {
    Ok(status) => {
      @debug.assert_eq(status.mode, "external")
      @debug.assert_eq(status.status, "external")
      @debug.assert_eq(status.url, "http://toolhost.local:19876")
    }
    Err(error) => fail("external restart must not fail: " + error)
  }
}

// --- Engine API lifecycle (injected exchange) -----------------------------------------

///|
#cfg(not(platform="windows"))
#derive(Eq, Debug)
struct ToolhostFake {
  requests : Array[String]
  bodies : Array[String]
  mut network_exists : Bool
  mut container : String?
  mut create_status : Int32
  mut create_body : String
  start_status : Int32
  delete_status : Int32
}

///|
#cfg(not(platform="windows"))
fn toolhost_fake() -> ToolhostFake {
  {
    requests: [],
    bodies: [],
    network_exists: true,
    container: None,
    create_status: 201,
    create_body: "{\"Id\":\"toolhost-id\"}",
    start_status: 204,
    delete_status: 204,
  }
}

///|
#cfg(not(platform="windows"))
fn toolhost_fake_exchange(fake : ToolhostFake) -> ToolhostExchange {
  async fn(_settings, request) {
    let _ = @async.sleep(0)
    fake.requests.push(request.verb + " " + request.path)
    match request.body {
      Some(body) => fake.bodies.push(body)
      None => ()
    }
    if request.verb == "GET" && request.path.has_prefix("/networks/") {
      if fake.network_exists {
        return Ok(SocketResponse::{ status: 200, body: "{}", })
      }
      return Ok(SocketResponse::{ status: 404, body: "{}", })
    }
    if request.verb == "POST" && request.path == "/networks/create" {
      return Ok(SocketResponse::{ status: 201, body: "{}", })
    }
    if request.verb == "GET" &&
      request.path.has_prefix("/containers/limes-toolhost/json") {
      match fake.container {
        Some(body) => return Ok(SocketResponse::{ status: 200, body, })
        None =>
          return Ok(SocketResponse::{
            status: 404,
            body: "{\"message\":\"no such container\"}",
          })
      }
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=limes-toolhost") {
      return Ok(SocketResponse::{
        status: fake.create_status,
        body: fake.create_body,
      })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(SocketResponse::{ status: fake.start_status, body: "", })
    }
    if request.verb == "DELETE" && request.path.has_prefix("/containers/") {
      return Ok(SocketResponse::{ status: fake.delete_status, body: "", })
    }
    Ok(SocketResponse::{ status: 500, body: "unexpected request", })
  }
}

///|
#cfg(not(platform="windows"))
async test "toolhost engine start: absent container is created with tools read-only and durable state; network created when missing" {
  let root = temp_root("limes-toolhost-start")
  let settings = toolhost_test_settings()
  let home = join_path(root, "state")
  let fake = toolhost_fake()
  fake.network_exists = false
  let status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:test",
      toolhost_fake_exchange(fake),
    ) {
    Ok(value) => value
    Err(error) => fail("start failed: " + error)
  }
  @debug.assert_eq(status.mode, "managed")
  @debug.assert_eq(status.status, "running")
  @debug.assert_eq(status.url, "http://limes-toolhost:19876")
  @debug.assert_eq(status.image, "limes-toolhost:test")
  // Tools dir is created host-owned under <home>/tools/active; durable idempotency state
  // lives beside it under <home>/tools/state (0700).
  let active = join_path(join_path(home, "tools"), "active")
  let state = join_path(join_path(home, "tools"), "state")
  check(
    @fs.kind(active, follow_symlink=false) is @fs.FileKind::Directory,
    "tools/active created",
  )
  check(
    @fs.kind(state, follow_symlink=false) is @fs.FileKind::Directory,
    "tools/state created alongside tools/active",
  )
  let mode = toolhost_stat(state, "%a")
  if mode.length() > 0 {
    @debug.assert_eq(mode, "700")
  }
  // Durable state alone is not an active tool: the lazy start rule still sees no tool.
  let active_entries = @fs.readdir(active, sort=true) catch { _ => [] }
  check(
    active_entries.is_empty(),
    "state dir does not count as an active tool",
  )
  let real_home = @fs.realpath(home) catch { _ => home }
  let real_active = @fs.realpath(active) catch { _ => active }
  let real_state = @fs.realpath(state) catch { _ => state }
  check(
    real_active.has_suffix("tools/active"),
    "resolved tools dir: " + real_active,
  )
  check(
    real_state.has_suffix("tools/state"),
    "resolved state dir: " + real_state,
  )
  if host_is_root() {
    let owner = toolhost_stat(state, "%u:%g")
    if owner.length() > 0 {
      @debug.assert_eq(owner, settings.user)
    }
  }
  // Requests: network inspect (404), network create, container inspect (404), create,
  // start. The mapping is /host/state/tools/{active,state} even when the console home is
  // a temp path under the host-visible /host/state root.
  @debug.assert_eq(fake.requests, [
    "GET /networks/limes-console-net", "POST /networks/create", "GET /containers/limes-toolhost/json",
    "POST /containers/create?name=limes-toolhost", "POST /containers/toolhost-id/start",
  ])
  check(fake.requests.length() == 5, fake.requests.join("\n"))
  let create_body = if fake.bodies.length() >= 1 {
    fake.bodies[fake.bodies.length() - 1]
  } else {
    ""
  }
  check(
    create_body.contains(":/tools:ro"),
    "tools bind is read-only: " + create_body,
  )
  check(
    create_body.contains("/host/state/tools/state:/state"),
    "durable state bind is rw at /state: " + create_body,
  )
  check(
    create_body.contains(
      "\"Env\":[\"LIMES_TOOLHOST_STATE=/state/idempotency.json\"]",
    ),
    "state env names its durable file: " + create_body,
  )
  check(
    create_body.contains("\"User\":\"1000:1000\""),
    "toolhost runs as settings.user: " + create_body,
  )
  check(
    !create_body.contains("\"UsernsMode\":\"keep-id\""),
    "non-Podman profile omits keep-id: " + create_body,
  )
  check(
    create_body.contains("limes-toolhost:test"),
    "uses the requested image: " + create_body,
  )
  check(!create_body.contains("PortBindings"), "no host port is published")
  check(create_body.contains("0.0.0.0:19876"), "listens on the console network")
  check(!create_body.contains("LIMES_API_KEY"), "no key in toolhost body")
  let _ = real_home
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "toolhost engine start: idempotent reuse only with durable state config; stale, stopped and foreign containers handled" {
  let root = temp_root("limes-toolhost-idem")
  let settings = toolhost_test_settings()
  let home = join_path(root, "state")
  let owned_labels = toolhost_labels()
  // Running owned: reused, no create/start/delete.
  let running = toolhost_fake()
  running.container = Some(toolhost_inspect_body(owned_labels, true, 0))
  let status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(running),
    ) {
    Ok(value) => value
    Err(error) => fail("start reuse failed: " + error)
  }
  @debug.assert_eq(status.status, "running")
  check(status.detail.contains("reused"), status.detail)
  @debug.assert_eq(running.requests, [
    "GET /networks/limes-console-net", "GET /containers/limes-toolhost/json",
  ])

  // Running owned but from a different image (for example after LIMES_TOOLHOST_IMAGE
  // changed): not reused; replaced so the new image and network take effect.
  let stale = toolhost_fake()
  stale.container = Some(
    toolhost_inspect_body(owned_labels, true, 0, image="limes-toolhost:old"),
  )
  let stale_status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(stale),
    ) {
    Ok(value) => value
    Err(error) => fail("stale-image replacement failed: " + error)
  }
  @debug.assert_eq(stale_status.status, "running")
  check(
    stale.requests.contains("DELETE /containers/toolhost-id?force=1"),
    stale.requests.join("\n"),
  )
  check(
    stale.requests.contains("POST /containers/create?name=limes-toolhost"),
    stale.requests.join("\n"),
  )

  // Running owned but created before durable state existed (no state bind/env/user): not
  // reused; replaced so idempotency moves from ephemeral to `<home>/tools/state`.
  let pre_durable = toolhost_fake()
  pre_durable.container = Some(
    toolhost_inspect_body(
      owned_labels,
      true,
      0,
      include_state_mount=false,
      include_state_env=false,
      include_user=false,
    ),
  )
  let pre_durable_status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(pre_durable),
    ) {
    Ok(value) => value
    Err(error) => fail("pre-durable replacement failed: " + error)
  }
  @debug.assert_eq(pre_durable_status.status, "running")
  check(
    pre_durable.requests.contains("DELETE /containers/toolhost-id?force=1"),
    pre_durable.requests.join("\n"),
  )
  check(
    pre_durable.requests.contains("POST /containers/create?name=limes-toolhost"),
    pre_durable.requests.join("\n"),
  )
  let pre_durable_body = if pre_durable.bodies.length() >= 1 {
    pre_durable.bodies[pre_durable.bodies.length() - 1]
  } else {
    ""
  }
  check(
    pre_durable_body.contains("/host/state/tools/state:/state"),
    "replacement mounts durable state: " + pre_durable_body,
  )

  // Running owned with the state mount/env but the wrong user: replaced, because the
  // container must run as the launcher user to write the state directory.
  let wrong_user = toolhost_fake()
  wrong_user.container = Some(
    toolhost_inspect_body(owned_labels, true, 0, user="0:0"),
  )
  let wrong_user_status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(wrong_user),
    ) {
    Ok(value) => value
    Err(error) => fail("wrong-user replacement failed: " + error)
  }
  @debug.assert_eq(wrong_user_status.status, "running")
  check(
    wrong_user.requests.contains("DELETE /containers/toolhost-id?force=1"),
    wrong_user.requests.join("\n"),
  )
  check(
    wrong_user.requests.contains("POST /containers/create?name=limes-toolhost"),
    wrong_user.requests.join("\n"),
  )

  // Stopped owned: delete by captured ID, then create+start.
  let stopped = toolhost_fake()
  stopped.container = Some(toolhost_inspect_body(owned_labels, false, 137))
  let status2 = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(stopped),
    ) {
    Ok(value) => value
    Err(error) => fail("start replace failed: " + error)
  }
  @debug.assert_eq(status2.status, "running")
  check(
    stopped.requests.contains("DELETE /containers/toolhost-id?force=1"),
    stopped.requests.join("\n"),
  )
  check(
    stopped.requests.contains("POST /containers/create?name=limes-toolhost"),
    stopped.requests.join("\n"),
  )

  // Foreign: refused softly, nothing created or deleted.
  let foreign = toolhost_fake()
  foreign.container = Some(
    toolhost_inspect_body(
      [
        ("app.kubernetes.io/name", "limes"),
        ("limes/console-role", "toolhost"),
        ("limes/console-managed-by", "someone-else"),
      ],
      true,
      0,
    ),
  )
  let status3 = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:dev",
      toolhost_fake_exchange(foreign),
    ) {
    Ok(value) => value
    Err(error) => fail("foreign start must be a soft failure: " + error)
  }
  @debug.assert_eq(status3.status, "failed")
  check(status3.detail.contains("refusing to replace"), status3.detail)
  for request in foreign.requests {
    check(
      !request.has_prefix("DELETE") && !request.contains("/create"),
      "foreign container is never replaced: " + request,
    )
  }
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "toolhost engine start: a missing image is a soft failed status with a build hint" {
  let root = temp_root("limes-toolhost-image")
  let settings = toolhost_test_settings()
  let home = join_path(root, "state")
  let fake = toolhost_fake()
  fake.create_status = 404
  fake.create_body = "{\"message\":\"No such image: limes-toolhost:missing\"}"
  let status = match
    engine_start_toolhost(
      settings,
      home,
      "limes-toolhost:missing",
      toolhost_fake_exchange(fake),
    ) {
    Ok(value) => value
    Err(error) =>
      fail("a missing image must be a failed status, not Err: " + error)
  }
  @debug.assert_eq(status.status, "failed")
  @debug.assert_eq(status.image, "limes-toolhost:missing")
  check(status.detail.contains("No such image"), status.detail)
  check(status.detail.contains("just image-toolhost"), status.detail)
  check(status.detail.contains("console keeps running"), status.detail)
  // No start was attempted after the failed create.
  check(
    !fake.requests.any(fn(request) { request.has_suffix("/start") }),
    fake.requests.join("\n"),
  )
  cleanup(root)
}

///|
#cfg(not(platform="windows"))
async test "toolhost engine stop and status: owned, absent, foreign and failed states" {
  let root = temp_root("limes-toolhost-status")
  let settings = toolhost_test_settings()
  let owned_labels = toolhost_labels()
  // Status of a running owned container.
  let running = toolhost_fake()
  running.container = Some(toolhost_inspect_body(owned_labels, true, 0))
  match engine_status_toolhost(settings, toolhost_fake_exchange(running)) {
    Ok(status) => {
      @debug.assert_eq(status.status, "running")
      @debug.assert_eq(status.mode, "managed")
      @debug.assert_eq(status.url, managed_toolhost_url)
    }
    Err(error) => fail("status failed: " + error)
  }
  // Status of an absent container: stopped, not an error.
  let absent = toolhost_fake()
  match engine_status_toolhost(settings, toolhost_fake_exchange(absent)) {
    Ok(status) => {
      @debug.assert_eq(status.status, "stopped")
      check(status.detail.contains("not present"), status.detail)
    }
    Err(error) => fail("absent status failed: " + error)
  }
  // Status of a foreign container: failed with detail, never treated as ours.
  let foreign = toolhost_fake()
  foreign.container = Some(
    toolhost_inspect_body([("app.kubernetes.io/name", "limes")], true, 0),
  )
  match engine_status_toolhost(settings, toolhost_fake_exchange(foreign)) {
    Ok(status) => {
      @debug.assert_eq(status.status, "failed")
      check(
        status.detail.contains("does not carry this console's toolhost labels"),
        status.detail,
      )
    }
    Err(error) => fail("foreign status failed: " + error)
  }
  // Stop an owned running container: delete by captured ID.
  let stop = toolhost_fake()
  stop.container = Some(toolhost_inspect_body(owned_labels, true, 0))
  match engine_stop_toolhost(settings, toolhost_fake_exchange(stop)) {
    Ok(status) => {
      @debug.assert_eq(status.status, "stopped")
      @debug.assert_eq(status.mode, "managed")
    }
    Err(error) => fail("stop failed: " + error)
  }
  check(
    stop.requests.contains("DELETE /containers/toolhost-id?force=1"),
    stop.requests.join("\n"),
  )
  // Stop of an absent container is idempotent success.
  let stop_absent = toolhost_fake()
  match engine_stop_toolhost(settings, toolhost_fake_exchange(stop_absent)) {
    Ok(status) => @debug.assert_eq(status.status, "stopped")
    Err(error) => fail("stop absent failed: " + error)
  }
  // Stop refuses a foreign container and never deletes it.
  let stop_foreign = toolhost_fake()
  stop_foreign.container = Some(
    toolhost_inspect_body(
      [("app.kubernetes.io/name", "limes"), ("limes/console-role", "toolhost")],
      true,
      0,
    ),
  )
  match engine_stop_toolhost(settings, toolhost_fake_exchange(stop_foreign)) {
    Ok(status) => {
      @debug.assert_eq(status.status, "failed")
      check(status.detail.contains("refusing to remove"), status.detail)
    }
    Err(error) => fail("stop foreign must be a soft failure: " + error)
  }
  check(
    !stop_foreign.requests.any(fn(request) { request.has_prefix("DELETE") }),
    stop_foreign.requests.join("\n"),
  )
  // A network/daemon failure is reported as failed status, not Err.
  let failing : ToolhostExchange = async fn(_settings, _request) {
    let _ = @async.sleep(0)
    Err(
      "could not call the Docker Engine API on /var/run/docker.sock: connect failed",
    )
  }
  match engine_status_toolhost(settings, failing) {
    Ok(status) => {
      @debug.assert_eq(status.status, "failed")
      check(status.detail.contains("connect failed"), status.detail)
    }
    Err(error) => fail("daemon failure must be a failed status: " + error)
  }
  cleanup(root)
}

// --- local CLI lifecycle ---------------------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "toolhost local start, reuse, status and stop through the runtime CLI" {
  let root = temp_root("limes-toolhost-local")
  let state = join_path(root, "state")
  let args_log = join_path(root, "args.log")
  let exists_marker = join_path(root, "exists")
  let script = join_path(root, "fake-runtime")
  @fs.mkdir(state, recursive=true, allow_existing=true) catch {
    error => fail("create state dir: " + error.to_string())
  }
  let home_real = @fs.realpath(state) catch { _ => state }
  let inspect_json = toolhost_inspect_body(
    toolhost_labels(),
    true,
    0,
    id="local-toolhost-id",
    image="limes-toolhost:test",
    network="limes-console-net",
    state_source=join_path(home_real, "tools/state"),
  )
  @fs.write_text(
    script,
    "#!/bin/sh\n" +
    "echo \"$@\" >> \"" +
    args_log +
    "\"\n" +
    "case \"$1\" in\n" +
    "  network) exit 0 ;;\n" +
    "  inspect)\n" +
    "    if [ -f \"" +
    exists_marker +
    "\" ]; then\n" +
    "      printf '%s\\n' '[" +
    inspect_json +
    "]'\n" +
    "      exit 0\n" +
    "    fi\n" +
    "    echo 'Error: No such container' >&2; exit 1 ;;\n" +
    "  run) : > \"" +
    exists_marker +
    "\"; echo local-toolhost-id; exit 0 ;;\n" +
    "  rm) rm -f \"" +
    exists_marker +
    "\"; exit 0 ;;\n" +
    "  *) exit 0 ;;\n" +
    "esac\n",
  ) catch {
    error => fail("write fake runtime: " + error.to_string())
  }
  @fs.chmod(script, 0o755) catch {
    _ => ()
  }
  let settings = LauncherSettings::new()
  settings.backend = LauncherBackend::Local
  settings.command = script
  settings.profile = RuntimeProfile::Docker
  settings.host_home = None
  let home = state
  // Start absent: run with the fixed command, tools bind (ro), state bind (rw), user, env
  // and no host port.
  let status = match
    toolhost_start(settings, home, "limes-toolhost:test", None) {
    Ok(value) => value
    Err(error) => fail("local start failed: " + error)
  }
  @debug.assert_eq(status.status, "running")
  @debug.assert_eq(status.image, "limes-toolhost:test")
  check(
    @fs.kind(exists_marker, follow_symlink=false) is @fs.FileKind::Regular,
    "the fake runtime created the container",
  )
  let log = @fs.read_text(args_log) catch { _ => "" }
  check(log.contains("run -d --name limes-toolhost"), log)
  check(log.contains("--network limes-console-net"), log)
  check(log.contains("--user 1000:1000"), log)
  check(log.contains("serve --tools-dir /tools --listen 0.0.0.0:19876"), log)
  check(log.contains(":/tools:ro"), log)
  check(
    log.contains(join_path(home_real, "tools/state") + ":/state"),
    "durable state mounted rw: " + log,
  )
  check(log.contains("LIMES_TOOLHOST_STATE=/state/idempotency.json"), log)
  check(!log.contains("--userns=keep-id"), log)
  check(!log.contains("--publish"), log)
  check(!log.contains(" -p "), log)
  // A second start while the owned container has the durable state config reuses it
  // instead of starting another container.
  let before_reuse = @fs.read_text(args_log) catch { _ => "" }
  let reuse = match
    toolhost_start(settings, home, "limes-toolhost:test", None) {
    Ok(value) => value
    Err(error) => fail("local reuse failed: " + error)
  }
  @debug.assert_eq(reuse.status, "running")
  check(reuse.detail.contains("reused"), reuse.detail)
  let after_reuse = @fs.read_text(args_log) catch { _ => "" }
  let reuse_tail = if after_reuse.length() >= before_reuse.length() {
    after_reuse[before_reuse.length():].to_owned()
  } else {
    after_reuse
  }
  check(
    !reuse_tail.contains("run -d"),
    "reuse did not run a container: " + reuse_tail,
  )
  // Status running, then stop removes it, then status is stopped.
  match toolhost_status(settings) {
    Ok(value) => @debug.assert_eq(value.status, "running")
    Err(error) => fail("local status failed: " + error)
  }
  match toolhost_stop(settings) {
    Ok(value) => @debug.assert_eq(value.status, "stopped")
    Err(error) => fail("local stop failed: " + error)
  }
  let log2 = @fs.read_text(args_log) catch { _ => "" }
  check(log2.contains("rm -f local-toolhost-id"), log2)
  match toolhost_status(settings) {
    Ok(value) => {
      @debug.assert_eq(value.status, "stopped")
      check(value.detail.contains("not present"), value.detail)
    }
    Err(error) => fail("local status after stop failed: " + error)
  }
  cleanup(root)
}
