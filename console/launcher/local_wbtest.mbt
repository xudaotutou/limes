///|
/// Fake-runtime tests for LocalLauncher: start ordering, key isolation, mounts,
/// preflight refusal, rollback by captured ID, label-validated stop by ID,
/// status/exited/unknown mapping, image policy, and diagnostics. Unix only.
#cfg(not(platform="windows"))
async test "local start: runs agent then gateway, key only in gateway env, mounts and record" {
  let fake = install_local("limes-launcher-start", "podman")
  let key = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  settings.selinux = SelinuxMode::On
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.owner = Some("alice")
  spec.project_id = Some("prj_" + "a".repeat(24))
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  let id = handle.session
  @debug.assert_eq(handle.backend, "local")
  @debug.assert_eq(handle.containers, ["limes-\{id}", "limes-\{id}-gateway"])
  @debug.assert_eq(handle.runtime, Some("podman"))
  match validate_session_id(id) {
    Ok(_) => ()
    Err(error) => fail("generated id invalid: \{error}")
  }
  let runs = runs(fake)
  @debug.assert_eq(runs.length(), 2)
  let agent = runs[0]
  let gateway = runs[1]
  @debug.assert_eq(arg_after(agent, "--name"), Some("limes-\{id}"))
  @debug.assert_eq(arg_after(gateway, "--name"), Some("limes-\{id}-gateway"))
  // Agent: user, hardening, labels, read-only seed, writable session/ephemeral, human ro.
  check(has_arg(agent, "--userns=keep-id"), "podman keep-id")
  check(has_arg(agent, "--user"), "agent --user")
  let mut has_user_value = false
  for i in 1..<agent.args.length() {
    if agent.args[i - 1] == "--user" {
      @debug.assert_eq(agent.args[i], "1000:1000")
      has_user_value = true
    }
  }
  check(has_user_value, "agent user value")
  check(has_arg(agent, "--read-only"), "agent read-only root")
  check(has_arg(agent, "app.kubernetes.io/name=limes"), "agent app label")
  check(has_arg(agent, "limes/session=\{id}"), "agent session label")
  check(has_arg(agent, "limes/managed-by=console"), "agent managed label")
  let session_dir = join_path(join_path(home, "sessions"), id)
  let workspace = join_path(join_path(home, "workspaces"), id)
  let human = join_path(join_path(home, "human"), id)
  let ephemeral = join_path(join_path(home, "ephemeral"), id)
  let real_home = @fs.realpath(home) catch { _ => home }
  let real_workspace = @fs.realpath(workspace) catch { _ => workspace }
  let real_session = @fs.realpath(session_dir) catch { _ => session_dir }
  let real_human = join_path(join_path(real_home, "human"), id)
  let real_ephemeral = join_path(join_path(real_home, "ephemeral"), id)
  check(has_arg(agent, "\{real_workspace}:/work:ro,z"), "workspace ro,z")
  check(has_arg(agent, "\{real_home}:/state:ro,z"), "state ro,z")
  check(
    has_arg(agent, "\{real_session}:/state/sessions/\{id}:z"),
    "session dir z",
  )
  check(
    has_arg(agent, "\{real_ephemeral}:/state/ephemeral/\{id}:z"),
    "ephemeral z",
  )
  check(has_arg(agent, "\{real_human}:/human:ro,z"), "human ro,z")
  check(
    has_arg(agent, "\{real_home}/skills:/skills:ro,z"),
    "home/skills mounted read-only at /skills",
  )
  check(has_arg(agent, "LIMES_SKILLS=/skills"), "agent LIMES_SKILLS")
  check(has_arg(agent, "LIMES_HOME=/state"), "agent LIMES_HOME")
  check(has_arg(agent, "LIMES_WORKDIR=/work"), "agent LIMES_WORKDIR")
  check(has_arg(agent, "LIMES_EPHEMERAL=1"), "agent ephemeral")
  check(has_arg(agent, "LIMES_HUMAN_DIR=/human"), "agent human dir")
  @debug.assert_eq(agent.args[agent.args.length() - 4], "run")
  @debug.assert_eq(agent.args[agent.args.length() - 3], "--session")
  @debug.assert_eq(agent.args[agent.args.length() - 2], id)
  @debug.assert_eq(agent.args[agent.args.length() - 1], "tidy the build")
  // Key isolation: agent env has no key and never mentions the name; gateway
  // inherits it from the runtime process and its argv carries the name only.
  check(!agent.key_in_env, "agent runtime must not see the key")
  check(!has_arg(agent, "LIMES_API_KEY"), "agent argv must not name the key")
  check(!contains(agent.args.join(" "), key), "key value never on any argv")
  check(!agent.forbidden_in_env, "console token/provider path stripped")
  check(gateway.key_in_env, "gateway runtime inherits the key")
  let mut key_named = false
  for i in 1..<gateway.args.length() {
    if gateway.args[i] == "LIMES_API_KEY" {
      @debug.assert_eq(gateway.args[i - 1], "-e")
      key_named = true
    }
  }
  check(key_named, "gateway argv names the key variable")
  check(
    !contains(gateway.args.join(" "), "LIMES_API_KEY="),
    "key not NAME=value",
  )
  check(!contains(gateway.args.join(" "), key), "key value not argv")
  check(
    !gateway.forbidden_in_env,
    "console token/provider path stripped for gateway",
  )
  check(
    has_arg(gateway, "--network=container:limes-\{id}"),
    "gateway shares netns",
  )
  check(
    has_arg(gateway, "LIMES_GATEWAY_LISTEN=127.0.0.1:18990"),
    "gateway listen",
  )
  check(
    has_arg(gateway, "LIMES_LEDGER_OWNER=alice"),
    "owner attribution on gateway",
  )
  check(has_arg(gateway, "limes/session=\{id}"), "gateway labels")
  check(has_arg(gateway, "--entrypoint"), "entrypoint flag")
  check(!has_arg(gateway, "--user"), "gateway keeps image user")
  @debug.assert_eq(gateway.args[gateway.args.length() - 2], gateway_entrypoint)
  @debug.assert_eq(gateway.args[gateway.args.length() - 1], "limes:test")
  // The image was inspected and, being present, not pulled.
  @debug.assert_eq(calls_with(fake, "image").length(), 1)
  @debug.assert_eq(calls_with(fake, "pull").length(), 0)
  // Directories and owner metadata.
  check(@fs.exists(session_dir), "session dir")
  check(@fs.exists(workspace), "workspace")
  check(@fs.exists(human), "human dir")
  check(@fs.exists(ephemeral), "ephemeral dir")
  let owner = match read_owner_file(session_dir) {
    Some(value) => value
    None => fail("owner file missing")
  }
  @debug.assert_eq(owner, "alice")
  // Launch record: one append-only line, no key, profile recorded.
  let record = match read_launch(home, id) {
    Ok(Some(value)) => value
    Ok(None) => fail("launch not recorded")
    Err(error) => fail("launch read failed: \{error}")
  }
  @debug.assert_eq(record.session, id)
  @debug.assert_eq(record.backend, "local")
  @debug.assert_eq(record.task, "tidy the build")
  @debug.assert_eq(record.containers, ["limes-\{id}", "limes-\{id}-gateway"])
  @debug.assert_eq(record.owner, Some("alice"))
  @debug.assert_eq(record.project_id, Some("prj_" + "a".repeat(24)))
  // The on-disk evidence keeps the Rust record shape; the profile stays in-memory.
  @debug.assert_eq(record.runtime, None)
  check(record.model_endpoint is Some(_), "endpoint recorded even when unset")
  let rows = db_launch_lines(home)
  @debug.assert_eq(rows.length(), 1)
  check(
    !rows.join("\n").contains(key),
    "provider key appeared in console.db launch rows",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: existing container names are refused before any run or pull" {
  let fake = install_local("limes-launcher-exists", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let session = "taken-1"
  let existing_name = "limes-\{session}"
  // An external same-name container is present in the runtime state.
  write_state(
    fake,
    "containers/\{existing_name}.json",
    "[{\"Id\":\"external-1\",\"State\":{\"Running\":true},\"Config\":{\"Labels\":{\"app\":\"somebody-else\"}}}]",
  )
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some(session)
  let error = match launcher.start(spec) {
    Ok(_) => fail("an existing container name must be refused")
    Err(error) => error
  }
  check(
    error.contains("already exists"),
    "refusal names the existing container: \{error}",
  )
  check(
    error.contains(existing_name),
    "refusal names which container: \{error}",
  )
  @debug.assert_eq(runs(fake).length(), 0)
  @debug.assert_eq(calls_with(fake, "pull").length(), 0)
  @debug.assert_eq(calls_with(fake, "rm").length(), 0)
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl for a refusal",
  )
  check(
    @fs.exists(join_path(fake.state, "containers/\{existing_name}.json")),
    "external container untouched",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local rollback: gateway failure removes only this run's captured agent ID" {
  let fake = install_local("limes-launcher-rollback-gw", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  write_state(fake, "fail-gateway", "")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("rollback-gw")
  let error = match launcher.start(spec) {
    Ok(_) => fail("gateway failure must fail the start")
    Err(error) => error
  }
  check(
    error.contains("could not start the gateway container"),
    "error context: \{error}",
  )
  @debug.assert_eq(runs(fake).length(), 2)
  let rm_calls = calls_with(fake, "rm")
  @debug.assert_eq(rm_calls.length(), 1)
  let rm = rm_calls[0]
  check(has_arg(rm, "-f"), "rm -f")
  check(has_arg(rm, "id-1"), "rollback removes the captured agent ID")
  check(
    !has_arg(rm, "limes-rollback-gw"),
    "rollback does not address by container name",
  )
  check(!has_arg(rm, "id-2"), "gateway never started")
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-rollback-gw.json")),
    "agent container removed",
  )
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl for a rolled-back start",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local rollback: record failure removes both captured container IDs" {
  let fake = install_local("limes-launcher-rollback-rec", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  // A directory where console.db must be makes the append fail.
  @fs.mkdir(
    join_path(home, @db.control_db_file),
    recursive=true,
    allow_existing=true,
  )
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("rollback-rec")
  let error = match launcher.start(spec) {
    Ok(_) => fail("record failure must fail the start")
    Err(error) => error
  }
  check(
    error.contains("could not record the launch"),
    "error context: \{error}",
  )
  check(
    error.contains("containers were removed"),
    "says rollback happened: \{error}",
  )
  @debug.assert_eq(runs(fake).length(), 2)
  let rm_calls = calls_with(fake, "rm")
  @debug.assert_eq(rm_calls.length(), 1)
  let rm = rm_calls[0]
  check(has_arg(rm, "id-1"), "agent ID removed")
  check(has_arg(rm, "id-2"), "gateway ID removed")
  check(!has_arg(rm, "limes-rollback-rec"), "not removed by name")
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-rollback-rec.json")),
    "agent removed",
  )
  check(
    !@fs.exists(
      join_path(fake.state, "containers/limes-rollback-rec-gateway.json"),
    ),
    "gateway removed",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local stop: validates labels, deletes by captured ID, and is idempotent" {
  let fake = install_local("limes-launcher-stop", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("stop-1")
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  check(
    @fs.exists(join_path(fake.state, "containers/limes-stop-1.json")),
    "agent container exists",
  )
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("stop failed: \{error}")
  }
  let rm_calls = calls_with(fake, "rm")
  @debug.assert_eq(rm_calls.length(), 1)
  let rm = rm_calls[0]
  check(has_arg(rm, "id-1"), "agent removed by ID")
  check(has_arg(rm, "id-2"), "gateway removed by ID")
  check(!has_arg(rm, "limes-stop-1"), "not removed by name")
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-stop-1.json")),
    "agent gone",
  )
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-stop-1-gateway.json")),
    "gateway gone",
  )
  // Second stop: inspect says missing, so no rm is issued and it is not an error.
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("second stop must be idempotent: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "rm").length(), 1)
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local stop: external or old same-name containers are refused and never removed" {
  let fake = install_local("limes-launcher-foreign", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  // 1. Old container: no labels at all.
  let handle = match handle_for_session("oldie-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let old_path = join_path(fake.state, "containers/limes-oldie-1.json")
  write_state(
    fake, "containers/limes-oldie-1.json", "[{\"Id\":\"old-1\",\"State\":{\"Running\":true}}]",
  )
  let error = match launcher.stop(handle) {
    Ok(_) => fail("an old unlabelled container must not be removed")
    Err(error) => error
  }
  check(error.contains("labels"), "refusal explains the label rule: \{error}")
  check(error.contains("rm -f"), "refusal offers the manual hint: \{error}")
  check(
    error.contains("old container"),
    "old container is named as such: \{error}",
  )
  @debug.assert_eq(calls_with(fake, "rm").length(), 0)
  check(@fs.exists(old_path), "old container left in place")
  // 2. A container managed by another session (wrong limes/session label).
  let other_path = join_path(fake.state, "containers/limes-other-1.json")
  write_state(
    fake, "containers/limes-other-1.json", "[{\"Id\":\"other-1\",\"State\":{\"Running\":true},\"Config\":{\"Labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/managed-by\":\"console\",\"limes/session\":\"someone-else\"}}}]",
  )
  let other_handle = match handle_for_session("other-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let error = match launcher.stop(other_handle) {
    Ok(_) => fail("another session's container must not be removed")
    Err(error) => error
  }
  check(error.contains("labels"), "session mismatch refused: \{error}")
  check(error.contains("rm -f"), "manual hint: \{error}")
  @debug.assert_eq(calls_with(fake, "rm").length(), 0)
  check(@fs.exists(other_path), "foreign container left in place")
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local stop: runtime failures in inspect/rm are errors, not silent success" {
  let fake = install_local("limes-launcher-stop-errors", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("stop-err")
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  // rm fails: the caller must see the runtime error.
  write_state(fake, "rm-fails", "")
  let error = match launcher.stop(handle) {
    Ok(_) => fail("rm failure must be reported")
    Err(error) => error
  }
  check(
    error.contains("could not remove the containers"),
    "rm failure context: \{error}",
  )
  check(
    @fs.exists(join_path(fake.state, "containers/limes-stop-err.json")),
    "containers remain",
  )
  // inspect stderr that is not a "not found" message is a runtime failure, not "already stopped".
  write_state(fake, "inspect-fails", "")
  let error = match launcher.stop(handle) {
    Ok(_) => fail("inspect failure must not read as already stopped")
    Err(error) => error
  }
  check(
    error.contains("could not inspect container"),
    "inspect failure context: \{error}",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local status: running, exited with code, and unknown on every failure" {
  let fake = install_local("limes-launcher-status", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let handle = match handle_for_session("status-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  // Running.
  write_state(
    fake, "containers/limes-status-1.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":true,\"ExitCode\":0}}]",
  )
  match launcher.status(handle) {
    Ok(SessionStatus::Running) => ()
    Ok(_) => fail("expected Running")
    Err(error) => fail(error)
  }
  // Exited with code 7.
  write_state(
    fake, "containers/limes-status-1.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":false,\"ExitCode\":7}}]",
  )
  match launcher.status(handle) {
    Ok(SessionStatus::Exited(code)) => @debug.assert_eq(code, 7)
    Ok(_) => fail("expected Exited(7)")
    Err(error) => fail(error)
  }
  // Missing container is Unknown.
  @fs.remove(join_path(fake.state, "containers/limes-status-1.json")) catch {
    _ => ()
  }
  match launcher.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("missing container must be Unknown")
    Err(error) => fail(error)
  }
  // An inspect that fails is Unknown, not an error.
  write_state(fake, "inspect-fails", "")
  match launcher.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("failed inspect must be Unknown")
    Err(error) => fail(error)
  }
  // A runtime that cannot be executed is Unknown, not an error.
  let missing_settings = local_settings(fake, RuntimeProfile::Podman)
  missing_settings.command = "/nonexistent/container-runtime"
  let missing = local_launcher(missing_settings, home)
  match missing.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("missing runtime must be Unknown")
    Err(error) => fail(error)
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local diagnose: only non-zero exits are failure evidence" {
  let fake = install_local("limes-launcher-diag", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let handle = match handle_for_session("diag-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  write_state(
    fake, "containers/limes-diag-1.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":false,\"ExitCode\":3}}]",
  )
  let diagnostics = match launcher.diagnose(handle) {
    Ok(Some(value)) => value
    Ok(None) => fail("non-zero exit must be reported")
    Err(error) => fail(error)
  }
  @debug.assert_eq(diagnostics.exit_code, Some(3))
  @debug.assert_eq(diagnostics.phase, None)
  @debug.assert_eq(diagnostics.containers.length(), 0)
  @debug.assert_eq(diagnostics.events.length(), 0)
  write_state(
    fake, "containers/limes-diag-1.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":false,\"ExitCode\":0}}]",
  )
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("exit 0 is not failure evidence")
    Err(error) => fail(error)
  }
  write_state(
    fake, "containers/limes-diag-1.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":true,\"ExitCode\":0}}]",
  )
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("running is not failure evidence")
    Err(error) => fail(error)
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local image policy: pull only when missing, never/always honoured" {
  let fake = install_local("limes-launcher-image", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  // Missing image: inspect fails, one pull happens, then start proceeds.
  write_state(fake, "image-missing", "")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("image-1")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start with missing image should pull: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "image").length(), 1)
  @debug.assert_eq(calls_with(fake, "pull").length(), 1)
  // Image now present: a second start never pulls again.
  let spec2 = SessionSpec::new("tidy the build")
  spec2.session = Some("image-2")
  match launcher.start(spec2) {
    Ok(_) => ()
    Err(error) => fail("second start failed: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "image").length(), 2)
  @debug.assert_eq(calls_with(fake, "pull").length(), 1)
  // Pull failure is a clear start failure with no container run and no record.
  write_state(fake, "image-missing", "")
  write_state(fake, "pull-fails", "")
  let spec3 = SessionSpec::new("tidy the build")
  spec3.session = Some("image-3")
  let error = match launcher.start(spec3) {
    Ok(_) => fail("pull failure must fail the start")
    Err(error) => error
  }
  check(
    error.contains("could not pull image"),
    "pull failure context: \{error}",
  )
  @debug.assert_eq(calls_with(fake, "pull").length(), 2)
  check(
    !@fs.exists(join_path(fake.state, "containers/limes-image-3.json")),
    "no container started",
  )
  let rows = db_launch_lines(home)
  check(!rows.join("\n").contains("image-3"), "no record for failed start")
  // Never: no inspect and no pull even when the image is missing.
  @fs.remove(join_path(fake.state, "pull-fails")) catch {
    _ => ()
  }
  let never = local_settings(fake, RuntimeProfile::Podman)
  never.pull = PullPolicy::Never
  let never_launcher = local_launcher(never, home)
  let before_image = calls_with(fake, "image").length()
  let before_pull = calls_with(fake, "pull").length()
  let spec4 = SessionSpec::new("tidy the build")
  spec4.session = Some("image-4")
  match never_launcher.start(spec4) {
    Ok(_) => ()
    Err(error) => fail("never policy should start without inspect: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "image").length(), before_image)
  @debug.assert_eq(calls_with(fake, "pull").length(), before_pull)
  // Always: pull even when present.
  let always = local_settings(fake, RuntimeProfile::Podman)
  always.pull = PullPolicy::Always
  let always_launcher = local_launcher(always, home)
  let spec5 = SessionSpec::new("tidy the build")
  spec5.session = Some("image-5")
  match always_launcher.start(spec5) {
    Ok(_) => ()
    Err(error) => fail("always policy failed: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "pull").length(), before_pull + 1)
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: invalid ids, blank task and missing key refuse before running" {
  let fake = install_local("limes-launcher-refusals", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let bad_id = SessionSpec::new("tidy")
  bad_id.session = Some("../escape")
  match launcher.start(bad_id) {
    Ok(_) => fail("escaping id must be refused")
    Err(error) =>
      check(error.contains("invalid session id"), "id error: \{error}")
  }
  match launcher.start(SessionSpec::new("   ")) {
    Ok(_) => fail("blank task must be refused")
    Err(error) =>
      check(error.contains("non-blank task"), "task error: \{error}")
  }
  let no_key = local_settings(fake, RuntimeProfile::Podman)
  no_key.provider_key_file = None
  let no_key_launcher = local_launcher(no_key, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("no-key-1")
  match no_key_launcher.start(spec) {
    Ok(_) => fail("missing key must fail")
    Err(error) =>
      check(error.contains("provider key file"), "key error: \{error}")
  }
  @debug.assert_eq(invocations(fake).length(), 0)
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local launcher: docker and kiri profiles send their argv shape" {
  for
    pair in [(RuntimeProfile::Docker, "docker"), (RuntimeProfile::Kiri, "kiri")] {
    let (profile, command_name) = pair
    let fake = install_local("limes-launcher-profile", command_name)
    let _ = write_key(fake)
    let home = new_home(fake, "home")
    let settings = local_settings(fake, profile)
    let launcher = local_launcher(settings, home)
    let spec = SessionSpec::new("tidy the build")
    match launcher.start(spec) {
      Ok(handle) => @debug.assert_eq(handle.runtime, Some(profile.as_str()))
      Err(error) => fail("start failed for \{command_name}: \{error}")
    }
    let runs = runs(fake)
    @debug.assert_eq(runs.length(), 2)
    let agent = runs[0]
    let gateway = runs[1]
    check(!has_arg(agent, "--userns=keep-id"), "\{command_name} no keep-id")
    check(
      has_arg(agent, "no-new-privileges:true"),
      "\{command_name} colon security option",
    )
    check(has_arg(agent, "--user"), "\{command_name} gets --user")
    check(has_arg(agent, "1000:1000"), "\{command_name} uses the default user")
    check(
      !has_arg(gateway, "--user"),
      "\{command_name} gateway keeps image user",
    )
    check(
      has_arg(gateway, "LIMES_AUDIT_FILE=/audit/usage.jsonl"),
      "\{command_name} gateway writes the audit ledger",
    )
    cleanup(fake.root)
  }
}

///|
#cfg(not(platform="windows"))
async fn stat_owner(path : String) -> String? {
  match run_program("stat", ["-c", "%u:%g", path], filtered_env(), None, None) {
    Ok(output) if output.exit_code == 0 => Some(output.stdout.trim().to_owned())
    _ => None
  }
}

///|
#cfg(not(platform="windows"))
async test "local start: the audit ledger is mounted at /audit in the gateway only" {
  let fake = install_local("limes-launcher-audit", "kiri")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Kiri)
  settings.selinux = SelinuxMode::On
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("audit-default")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let runs = runs(fake)
  @debug.assert_eq(runs.length(), 2)
  let agent = runs[0]
  let gateway = runs[1]
  let real_home = @fs.realpath(home) catch { _ => home }
  let audit_dir = join_path(real_home, "audit")
  check(@fs.exists(audit_dir), "host audit directory created")
  check(
    has_arg(gateway, "\{audit_dir}:/audit:z"),
    "gateway mounts the audit directory rw at /audit with SELinux label",
  )
  check(
    has_arg(gateway, "LIMES_AUDIT_FILE=/audit/usage.jsonl"),
    "gateway ledger path matches the console audit file",
  )
  check(
    !has_arg(agent, "\{audit_dir}:/audit:z"),
    "agent never gets the audit mount",
  )
  check(
    !contains(agent.args.join(" "), "LIMES_AUDIT_FILE"),
    "agent never sees the audit path",
  )
  check(has_arg(agent, "--user"), "kiri agent gets --user")
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: a custom audit file maps its directory to /audit and keeps its basename" {
  let fake = install_local("limes-launcher-audit-custom", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let custom_dir = join_path(fake.root, "ledger")
  let custom_file = join_path(custom_dir, "spend.jsonl")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = LocalLauncher::new_with_audit_file(settings, home, custom_file)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("audit-custom")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let runs = runs(fake)
  @debug.assert_eq(runs.length(), 2)
  let agent = runs[0]
  let gateway = runs[1]
  let real_dir = @fs.realpath(custom_dir) catch { _ => custom_dir }
  check(
    has_arg(gateway, "\{real_dir}:/audit"),
    "custom audit directory mounted rw at /audit",
  )
  check(
    has_arg(gateway, "LIMES_AUDIT_FILE=/audit/spend.jsonl"),
    "gateway ledger uses the custom basename",
  )
  check(
    !contains(agent.args.join(" "), "spend.jsonl"),
    "agent sees neither the audit path nor its basename",
  )
  check(@fs.exists(custom_dir), "custom audit directory created")
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: an audit directory that exposes LIMES_HOME is refused before running" {
  let fake = install_local("limes-launcher-audit-ancestor", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  // Its parent is the temp root that contains LIMES_HOME: mounting it rw would expose
  // the whole console home (session records included) to the gateway.
  let launcher = LocalLauncher::new_with_audit_file(
    settings,
    home,
    join_path(fake.root, "usage.jsonl"),
  )
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("audit-ancestor")
  let error = match launcher.start(spec) {
    Ok(_) => fail("an audit mount exposing LIMES_HOME must be refused")
    Err(error) => error
  }
  check(error.contains("LIMES_HOME"), "refusal names LIMES_HOME: \{error}")
  check(
    error.contains("dedicated directory"),
    "refusal tells the operator where to put the ledger: \{error}",
  )
  check(error.contains("/audit"), "refusal names the mount: \{error}")
  @debug.assert_eq(runs(fake).length(), 0)
  @debug.assert_eq(calls_with(fake, "pull").length(), 0)
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl for the refusal",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: audit ledgers inside LIMES_HOME are allowed only under audit/" {
  let fake = install_local("limes-launcher-audit-inside", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  // Mounting any other home subdirectory at /audit would hand the gateway session
  // records, ephemeral workspaces or the human channel read-write.
  for sub in ["sessions", "ephemeral", "human", "workspaces"] {
    let launcher = LocalLauncher::new_with_audit_file(
      settings,
      home,
      join_path(join_path(home, sub), "usage.jsonl"),
    )
    let spec = SessionSpec::new("tidy the build")
    spec.session = Some("audit-guard-\{sub}")
    let error = match launcher.start(spec) {
      Ok(_) => fail("an audit directory under home/\{sub} must be refused")
      Err(error) => error
    }
    check(error.contains("LIMES_HOME"), "refusal names LIMES_HOME: \{error}")
    check(
      error.contains("not under"),
      "refusal explains the only allowed in-home location: \{error}",
    )
    check(error.contains("/audit"), "refusal names the audit mount: \{error}")
  }
  @debug.assert_eq(runs(fake).length(), 0)
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl for the refused in-home locations",
  )
  // <home>/audit/sub is a subdirectory of the allowed audit root and may be mounted.
  let sub_dir = join_path(join_path(home, "audit"), "sub")
  let allowed = LocalLauncher::new_with_audit_file(
    settings,
    home,
    join_path(sub_dir, "usage.jsonl"),
  )
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("audit-sub")
  match allowed.start(spec) {
    Ok(_) => ()
    Err(error) => fail("audit under home/audit/sub must be allowed: \{error}")
  }
  let runs = runs(fake)
  @debug.assert_eq(runs.length(), 2)
  let gateway = runs[1]
  let real_sub = @fs.realpath(sub_dir) catch { _ => sub_dir }
  check(
    has_arg(gateway, "\{real_sub}:/audit"),
    "audit subdirectory mounted at /audit",
  )
  check(
    has_arg(gateway, "LIMES_AUDIT_FILE=/audit/usage.jsonl"),
    "ledger path keeps the basename under /audit",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: a blocked audit directory fails before any container runs" {
  let fake = install_local("limes-launcher-audit-fail", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let blocker = join_path(fake.root, "blocker")
  @fs.write_text(blocker, "not a directory")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = LocalLauncher::new_with_audit_file(
    settings,
    home,
    join_path(blocker, "usage.jsonl"),
  )
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("audit-fail")
  let error = match launcher.start(spec) {
    Ok(_) => fail("a blocked audit directory must fail the start")
    Err(error) => error
  }
  check(
    error.contains("blocker"),
    "error names the blocked audit directory: \{error}",
  )
  @debug.assert_eq(runs(fake).length(), 0)
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl for the failed start",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: a root console hands writable dirs to the container users" {
  let fake = install_local("limes-launcher-root", "kiri")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Kiri)
  // The agent and gateway run as different users: the agent follows
  // LIMES_LAUNCHER_USER, the gateway keeps the image's default user (1000:1000).
  settings.user = "2000:2000"
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("root-owner")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let real_home = @fs.realpath(home) catch { _ => home }
  let session_dir = join_path(join_path(real_home, "sessions"), "root-owner")
  let ephemeral = join_path(join_path(real_home, "ephemeral"), "root-owner")
  let audit = join_path(real_home, "audit")
  let root = host_is_root()
  if root {
    // The root-run console provisioned the same ownership a non-root operator would:
    // the agent's directories belong to 2000:2000, the audit directory (gateway only)
    // belongs to the image's default user 1000:1000.
    @debug.assert_eq(stat_owner(session_dir), Some("2000:2000"))
    @debug.assert_eq(stat_owner(ephemeral), Some("2000:2000"))
    @debug.assert_eq(stat_owner(audit), Some("1000:1000"))
  } else {
    // A non-root console does not need to change ownership; its uid already owns the
    // directories, so the start must not try to chown them to another user.
    check(@fs.exists(session_dir), "session dir exists")
    check(@fs.exists(ephemeral), "ephemeral dir exists")
    check(@fs.exists(audit), "audit dir exists")
  }
  // In both cases the gateway's audit directory exists and was not handed to the agent.
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "local start: a root console reports a failed ownership handoff cleanly" {
  if !host_is_root() {
    // The ownership handoff only runs for a root console; the mapping itself is covered
    // by the pure root_ownership test.
    return
  }
  let fake = install_local("limes-launcher-root-fail", "kiri")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Kiri)
  settings.user = "no-such-user-limes-xyz"
  let launcher = local_launcher(settings, home)
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("root-fail")
  let error = match launcher.start(spec) {
    Ok(_) => fail("an unknown owner must fail the root handoff")
    Err(error) => error
  }
  check(
    error.contains("could not give") || error.contains("could not run chown"),
    "error names the failed handoff: \{error}",
  )
  check(
    error.contains("LIMES_LAUNCHER_USER"),
    "error tells the operator how to fix it: \{error}",
  )
  check(
    error.contains("Use a LIMES_LAUNCHER_USER") ||
    error.contains("LIMES_LAUNCHER_USER=\""),
    "error points at the user setting: \{error}",
  )
  @debug.assert_eq(runs(fake).length(), 0)
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "failed handoff leaves no legacy launches.jsonl",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "runtime: a binary being written (ETXTBSY) is waited out, not reported unknown" {
  let fake = install_local("limes-launcher-busy", "podman")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = local_settings(fake, RuntimeProfile::Podman)
  let launcher = local_launcher(settings, home)
  let handle = match handle_for_session("busy-check") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  write_state(
    fake, "containers/limes-busy-check.json", "[{\"Id\":\"id-1\",\"State\":{\"Running\":true,\"ExitCode\":0}}]",
  )
  // Hold the runtime script open for writing: Linux refuses to exec it until the
  // descriptor closes, which is the transient condition the retry exists for.
  let writer = @fs.open(fake.command, mode=WriteOnly, create_mode=OpenExisting) catch {
    _ => fail("could not hold the fake runtime open for writing")
  }
  let results : Array[SessionStatus] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      @async.sleep(35)
      writer.close()
    })
    let status = match launcher.status(handle) {
      Ok(value) => value
      Err(_) => SessionStatus::Unknown
    }
    results.push(status)
  })
  @debug.assert_eq(results.length(), 1)
  match results[0] {
    SessionStatus::Running => ()
    _ =>
      fail(
        "a binary busy for a moment must be waited out, not reported Unknown",
      )
  }
  cleanup(fake.root)
}
