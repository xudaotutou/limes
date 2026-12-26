///|
/// Fake-kubectl tests for K8sLauncher: manifest on stdin, key only in the gateway
/// (inline or Secret), create failure, status phases, label-checked stop/idempotency,
/// failure diagnostics with bounded events, and the shared human PVC. Unix only.

///|
#cfg(not(platform="windows"))
fn managed_pod_json(session : String, status_fields : String) -> String raise {
  let name = match pod_name(session) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let label = match session_label_value(session) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  "{\"metadata\":{\"name\":\"\{name}\",\"labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/managed-by\":\"console\",\"limes/session\":\"\{label}\"}},\"status\":{\{status_fields}}}"
}

///|
#cfg(not(platform="windows"))
fn foreign_pod_json(session : String, status_fields : String) -> String raise {
  let name = match pod_name(session) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  "{\"metadata\":{\"name\":\"\{name}\",\"labels\":{\"app\":\"somebody-else\"}},\"status\":{\{status_fields}}}"
}

///|
#cfg(not(platform="windows"))
fn k8s_pod_for(session : String) -> String raise {
  match pod_name(session) {
    Ok(value) => value
    Err(error) => fail(error)
  }
}

///|
#cfg(not(platform="windows"))
async fn set_pod(fake : FakeRuntime, status_fields : String) -> Unit {
  write_state(fake, "pod.json", managed_pod_json("status-check", status_fields))
}

///|
fn k8s_container(containers : Array[Json], name : String) -> Json raise {
  for container in containers {
    if json_get_string(container, "name") == Some(name) {
      return container
    }
  }
  fail("missing container " + name)
}

///|
fn k8s_volume(volumes : Array[Json], name : String) -> Json raise {
  for volume in volumes {
    if json_get_string(volume, "name") == Some(name) {
      return volume
    }
  }
  fail("missing volume " + name)
}

///|
fn k8s_manifest_containers(manifest : Json) -> Array[Json] raise {
  match json_path(manifest, ["spec", "containers"]) {
    Some(value) =>
      match json_array(value) {
        Some(items) => items
        None => fail("containers is not an array")
      }
    None => fail("manifest has no containers")
  }
}

///|
fn k8s_manifest_volumes(manifest : Json) -> Array[Json] raise {
  match json_path(manifest, ["spec", "volumes"]) {
    Some(value) =>
      match json_array(value) {
        Some(items) => items
        None => fail("volumes is not an array")
      }
    None => fail("manifest has no volumes")
  }
}

///|
#cfg(not(platform="windows"))
async test "k8s start: Pod manifest on stdin, key only on gateway, namespace and record" {
  let fake = install_kubectl("limes-launcher-k8s-start")
  let key = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail("K8sLauncher::new failed: \{error}")
  }
  let spec = SessionSpec::new("tidy the build")
  spec.model = Some("test-model")
  spec.owner = Some("alice")
  spec.project_id = Some("prj_" + "a".repeat(24))
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  let id = handle.session
  let pod = k8s_pod_for(id)
  @debug.assert_eq(handle.backend, "k8s")
  @debug.assert_eq(handle.containers, [pod])
  @debug.assert_eq(handle.runtime, None)
  check(valid_dns1123_label(pod), "pod name is DNS-1123")
  check(pod.has_prefix("limes-"), "pod prefix")
  let creates = calls_with(fake, "create")
  @debug.assert_eq(creates.length(), 1)
  let create = creates[0]
  @debug.assert_eq(create.args[0], "--namespace")
  @debug.assert_eq(create.args[1], "limes")
  check(has_arg(create, "-f"), "create -f")
  check(has_arg(create, "-"), "create reads stdin (-)")
  let payload = stdin_text(fake, create.number)
  let manifest = parse_json(payload)
  @debug.assert_eq(json_path_string(manifest, ["apiVersion"]), Some("v1"))
  @debug.assert_eq(json_path_string(manifest, ["kind"]), Some("Pod"))
  @debug.assert_eq(json_path_string(manifest, ["metadata", "name"]), Some(pod))
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", app_name_label]),
    Some("limes"),
  )
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", managed_by_label]),
    Some("console"),
  )
  let label = match session_label_value(id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(
    json_path_string(manifest, ["metadata", "labels", session_label]),
    Some(label),
  )
  let containers = k8s_manifest_containers(manifest)
  @debug.assert_eq(containers.length(), 2)
  let agent = k8s_container(containers, "agent")
  let gateway = k8s_container(containers, "gateway")
  check(json_get(agent, "securityContext") is Some(_), "agent securityContext")
  check(
    json_path_bool(agent, ["securityContext", "readOnlyRootFilesystem"]) ==
    Some(true),
    "agent ro root",
  )
  check(
    json_path_bool(agent, ["securityContext", "allowPrivilegeEscalation"]) ==
    Some(false),
    "agent no escalation",
  )
  // The agent container never carries the key or the provider override.
  check(!env_has(agent, "LIMES_API_KEY"), "agent has no key env")
  @debug.assert_eq(
    env_value(agent, "LIMES_API_BASE"),
    Some("http://127.0.0.1:18990/v1"),
  )
  @debug.assert_eq(env_value(agent, "LIMES_MODEL"), Some("test-model"))
  // The gateway is the key's only home and gets the ledger owner.
  @debug.assert_eq(env_value(gateway, "LIMES_API_KEY"), Some(key))
  @debug.assert_eq(env_value(gateway, "LIMES_LEDGER_OWNER"), Some("alice"))
  check(!agent.stringify().contains(key), "key never in agent container")
  // kubectl never sees the key in its own environment or argv; only create gets it on stdin.
  for call in invocations(fake) {
    check(!call.key_in_env, "kubectl environment must not carry the key")
    check(
      !call.forbidden_in_env,
      "kubectl environment must not carry console secrets",
    )
    check(
      !contains(call.args.join(" "), key),
      "key must never be in kubectl argv",
    )
    if !has_subcommand(call, "create") {
      check(
        !stdin_text(fake, call.number).contains(key),
        "only create may carry the key",
      )
    }
  }
  // The launch row lives in console.db and names the Pod.
  let record = match read_launch(home, id) {
    Ok(Some(value)) => value
    Ok(None) => fail("launch record missing")
    Err(error) => fail(error)
  }
  @debug.assert_eq(record.backend, "k8s")
  @debug.assert_eq(record.task, "tidy the build")
  @debug.assert_eq(record.containers, [pod])
  @debug.assert_eq(record.owner, Some("alice"))
  @debug.assert_eq(record.project_id, Some("prj_" + "a".repeat(24)))
  @debug.assert_eq(record.human_claim, None)
  @debug.assert_eq(record.runtime, None)
  let rows = db_launch_lines(home)
  @debug.assert_eq(rows.length(), 1)
  check(
    !rows.join("\n").contains(key),
    "key leaked into console.db launch rows",
  )
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl written",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s start: a Secret reference wins and the console never reads the key file" {
  let fake = install_kubectl("limes-launcher-k8s-secret")
  let key = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  settings.key_secret = Some("limes-credentials")
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("secret-1")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let create = calls_with(fake, "create")[0]
  let manifest = parse_json(stdin_text(fake, create.number))
  let containers = k8s_manifest_containers(manifest)
  let gateway = k8s_container(containers, "gateway")
  let key_entry = match json_path(gateway, ["env"]) {
    Some(value) =>
      match json_array(value) {
        Some(items) => {
          let mut found : Json? = None
          for item in items {
            if json_get_string(item, "name") == Some("LIMES_API_KEY") {
              found = Some(item)
            }
          }
          match found {
            Some(value) => value
            None => fail("no key env")
          }
        }
        None => fail("env is not an array")
      }
    None => fail("no gateway env")
  }
  @debug.assert_eq(
    json_path_string(key_entry, ["valueFrom", "secretKeyRef", "name"]),
    Some("limes-credentials"),
  )
  @debug.assert_eq(
    json_path_string(key_entry, ["valueFrom", "secretKeyRef", "key"]),
    Some("provider-key"),
  )
  check(json_get(key_entry, "value") is None, "no inline key with a Secret")
  check(!stdin_text(fake, create.number).contains(key), "key file was not read")
  check(
    !env_has(k8s_container(containers, "agent"), "LIMES_API_KEY"),
    "agent no key",
  )
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s start: create failure writes no record; startup validates kubectl and settings" {
  let fake = install_kubectl("limes-launcher-k8s-fail")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  write_state(fake, "create-fails", "")
  let settings = k8s_settings(fake)
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("create-fail-1")
  let error = match launcher.start(spec) {
    Ok(_) => fail("create failure must fail the start")
    Err(error) => error
  }
  check(error.contains("could not create Pod"), "error context: \{error}")
  @debug.assert_eq(db_launch_lines(home).length(), 0)
  check(
    !@fs.exists(join_path(home, "launches.jsonl")),
    "no legacy launches.jsonl on create failure",
  )
  @debug.assert_eq(calls_with(fake, "create").length(), 1)
  // Startup refuses a missing kubectl with an actionable message.
  let missing = k8s_settings(fake)
  missing.command = "/nonexistent/kubectl"
  match K8sLauncher::new(missing, home) {
    Ok(_) => fail("missing kubectl must fail at startup")
    Err(error) => {
      check(error.contains("kubectl"), "names kubectl: \{error}")
      check(
        error.contains("LIMES_LAUNCHER_CMD"),
        "names the override: \{error}",
      )
    }
  }
  match launcher_from_config(missing, home) {
    Ok(_) => fail("launcher_from_config must fail for k8s without kubectl")
    Err(error) =>
      check(error.contains("kubectl"), "from_config context: \{error}")
  }
  // Settings validation: namespace, Secret name, ConfigMap names, pull policy, key source.
  let bad = k8s_settings(fake)
  bad.kube_namespace = Some("Bad_NS")
  match validate_k8s_settings(bad) {
    Err(error) =>
      check(error.contains("LIMES_LAUNCHER_NAMESPACE"), "namespace error")
    Ok(_) => fail("bad namespace accepted")
  }
  let bad_secret = k8s_settings(fake)
  bad_secret.key_secret = Some("Bad Secret")
  match validate_k8s_settings(bad_secret) {
    Err(error) =>
      check(error.contains("LIMES_LAUNCHER_KEY_SECRET"), "secret error")
    Ok(_) => fail("bad secret accepted")
  }
  let bad_pull = k8s_settings(fake)
  bad_pull.image_pull_policy = "Sometimes"
  match validate_k8s_settings(bad_pull) {
    Err(error) =>
      check(error.contains("LIMES_LAUNCHER_PULL_POLICY"), "pull policy error")
    Ok(_) => fail("bad pull policy accepted")
  }
  let bad_config = k8s_settings(fake)
  bad_config.skills_config_map = Some("Bad_CM")
  match validate_k8s_settings(bad_config) {
    Err(error) =>
      check(
        error.contains("LIMES_LAUNCHER_SKILLS_CONFIGMAP"),
        "configmap error",
      )
    Ok(_) => fail("bad configmap accepted")
  }
  let no_key = k8s_settings(fake)
  no_key.provider_key_file = None
  no_key.key_secret = None
  match validate_k8s_settings(no_key) {
    Err(error) => {
      check(error.contains("LIMES_PROVIDER_KEY_FILE"), "names key file")
      check(error.contains("LIMES_LAUNCHER_KEY_SECRET"), "names key secret")
    }
    Ok(_) => fail("no key source accepted")
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s settings: provider lease needs no key and warns when a key source is configured" {
  let fake = install_kubectl("limes-launcher-k8s-lease")
  let home = new_home(fake, "home")
  // Lease only: no key file and no Secret is a valid K8s config now.
  let lease_only = k8s_settings(fake)
  lease_only.provider_key_file = None
  lease_only.key_secret = None
  lease_only.provider_lease = true
  lease_only.mcp_internal_url = Some("http://limes-console:18991")
  lease_only.mcp_internal_token = Some("service-token")
  match validate_k8s_settings(lease_only) {
    Ok(_) => ()
    Err(error) => fail("lease-only K8s settings were rejected: \{error}")
  }
  @debug.assert_eq(provider_key_notice(lease_only), None)
  let lease_launcher = match K8sLauncher::new(lease_only, home) {
    Ok(value) => value
    Err(error) => fail("lease-only K8s startup failed: \{error}")
  }
  let spec = SessionSpec::new("lease task")
  spec.session = Some("lease-1")
  match lease_launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("lease-only K8s start failed: \{error}")
  }
  let create = calls_with(fake, "create")[0]
  let manifest = parse_json(stdin_text(fake, create.number))
  let containers = k8s_manifest_containers(manifest)
  let lease_agent = k8s_container(containers, "agent")
  let lease_gateway = k8s_container(containers, "gateway")
  check(
    !env_has(lease_agent, "LIMES_API_KEY"),
    "lease agent has no provider key",
  )
  check(
    !env_has(lease_gateway, "LIMES_API_KEY"),
    "lease gateway has no provider key",
  )
  @debug.assert_eq(env_value(lease_gateway, "LIMES_PROVIDER_LEASE"), Some("1"))
  @debug.assert_eq(
    env_value(lease_gateway, "LIMES_CONSOLE_INTERNAL_URL"),
    Some("http://limes-console:18991"),
  )
  @debug.assert_eq(env_value(lease_gateway, "LIMES_API_BASE"), None)
  // A leftover Secret is tolerated but ignored, and the startup notice names it.
  let lease_with_secret = k8s_settings(fake)
  lease_with_secret.provider_lease = true
  lease_with_secret.mcp_internal_url = Some("http://limes-console:18991")
  lease_with_secret.mcp_internal_token = Some("service-token")
  lease_with_secret.key_secret = Some("limes-credentials")
  match validate_k8s_settings(lease_with_secret) {
    Ok(_) => ()
    Err(error) => fail("lease + Secret K8s settings were rejected: \{error}")
  }
  match provider_key_notice(lease_with_secret) {
    Some(notice) => {
      check(notice.contains("warning:"), "warning prefix: \{notice}")
      check(notice.contains("provider leasing"), "names lease mode: \{notice}")
      check(
        notice.contains("LIMES_LAUNCHER_KEY_SECRET"),
        "names the key Secret: \{notice}",
      )
      check(
        notice.contains("limes-credentials"),
        "names the configured Secret: \{notice}",
      )
      check(
        notice.contains("LIMES_PROVIDER_KEY_FILE"),
        "names the key file too: \{notice}",
      )
      check(
        notice.contains("ignored"),
        "says the key source is ignored: \{notice}",
      )
      check(!notice.contains("\n"), "one-line warning: \{notice}")
    }
    None => fail("configured key source under lease produced no warning")
  }
  match K8sLauncher::new(lease_with_secret, home) {
    Ok(_) => ()
    Err(error) => fail("lease + Secret startup failed: \{error}")
  }
  // A key file alone gets a notice naming the file, not an unconfigured Secret.
  let lease_with_file = k8s_settings(fake)
  lease_with_file.provider_lease = true
  lease_with_file.key_secret = None
  match provider_key_notice(lease_with_file) {
    Some(notice) => {
      check(
        notice.contains("LIMES_PROVIDER_KEY_FILE"),
        "names the key file: \{notice}",
      )
      check(
        !notice.contains("LIMES_LAUNCHER_KEY_SECRET"),
        "does not name an unconfigured Secret: \{notice}",
      )
      check(
        notice.contains("ignored"),
        "says the key file is ignored: \{notice}",
      )
    }
    None => fail("configured key file under lease produced no warning")
  }
  // Without leasing, a key source is still required.
  let no_lease_no_key = k8s_settings(fake)
  no_lease_no_key.provider_key_file = None
  no_lease_no_key.key_secret = None
  no_lease_no_key.provider_lease = false
  @debug.assert_eq(provider_key_notice(no_lease_no_key), None)
  match validate_k8s_settings(no_lease_no_key) {
    Err(error) => {
      check(
        error.contains("LIMES_PROVIDER_KEY_FILE"),
        "names key file: \{error}",
      )
      check(
        error.contains("LIMES_LAUNCHER_KEY_SECRET"),
        "names key secret: \{error}",
      )
    }
    Ok(_) => fail("non-lease K8s settings without a key source were accepted")
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s status: phases, exit codes, missing and foreign/failing kubectl" {
  let fake = install_kubectl("limes-launcher-k8s-status")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let handle = match handle_for_backend("status-check", "k8s") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  set_pod(fake, "\"phase\":\"Running\"")
  match launcher.status(handle) {
    Ok(SessionStatus::Running) => ()
    Ok(_) => fail("Running phase expected")
    Err(error) => fail(error)
  }
  set_pod(fake, "\"phase\":\"Pending\"")
  match launcher.status(handle) {
    Ok(SessionStatus::Running) => ()
    Ok(_) => fail("Pending counts as running")
    Err(error) => fail(error)
  }
  set_pod(
    fake, "\"phase\":\"Succeeded\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":0}}}]",
  )
  match launcher.status(handle) {
    Ok(SessionStatus::Exited(code)) => @debug.assert_eq(code, 0)
    Ok(_) => fail("Succeeded exit 0 expected")
    Err(error) => fail(error)
  }
  set_pod(
    fake, "\"phase\":\"Failed\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":1}}}]",
  )
  match launcher.status(handle) {
    Ok(SessionStatus::Exited(code)) => @debug.assert_eq(code, 1)
    Ok(_) => fail("Failed exit 1 expected")
    Err(error) => fail(error)
  }
  set_pod(fake, "\"phase\":\"Succeeded\"")
  match launcher.status(handle) {
    Ok(SessionStatus::Exited(code)) => @debug.assert_eq(code, 0)
    Ok(_) => fail("fallback exit 0 expected")
    Err(error) => fail(error)
  }
  set_pod(fake, "\"phase\":\"Failed\"")
  match launcher.status(handle) {
    Ok(SessionStatus::Exited(code)) => @debug.assert_eq(code, 1)
    Ok(_) => fail("fallback exit 1 expected")
    Err(error) => fail(error)
  }
  set_pod(fake, "\"phase\":\"SomethingNew\"")
  match launcher.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("unknown phase must be Unknown")
    Err(error) => fail(error)
  }
  @fs.remove(join_path(fake.state, "pod.json")) catch {
    _ => ()
  }
  match launcher.status(handle) {
    Ok(SessionStatus::Unknown) => ()
    Ok(_) => fail("missing Pod must be Unknown")
    Err(error) => fail(error)
  }
  // A Pod without the console labels is not ours to read.
  write_state(
    fake,
    "pod.json",
    foreign_pod_json("status-check", "\"phase\":\"Running\""),
  )
  match launcher.status(handle) {
    Ok(_) => fail("foreign Pod must be refused")
    Err(error) =>
      check(
        error.contains("labels") || error.contains("another controller"),
        "label refusal: \{error}",
      )
  }
  // A kubectl that answers with an unexpected error is surfaced.
  write_state(fake, "get-fails", "")
  match launcher.status(handle) {
    Ok(_) => fail("Forbidden must be an error")
    Err(error) =>
      check(
        error.contains("could not read Pod"),
        "status error context: \{error}",
      )
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s stop: verifies labels before delete, deletes by Pod, and is idempotent" {
  let fake = install_kubectl("limes-launcher-k8s-stop")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let handle = match handle_for_backend("stop-check", "k8s") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let pod = k8s_pod_for("stop-check")
  write_state(
    fake,
    "pod.json",
    managed_pod_json("stop-check", "\"phase\":\"Running\""),
  )
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("stop failed: \{error}")
  }
  let gets = calls_with(fake, "get")
  let deletes = calls_with(fake, "delete")
  @debug.assert_eq(gets.length(), 1)
  @debug.assert_eq(deletes.length(), 1)
  let delete = deletes[0]
  check(has_arg(delete, "pod"), "delete pod")
  check(has_arg(delete, pod), "delete names the Pod")
  check(has_arg(delete, "--grace-period=5"), "grace period")
  check(gets[0].number < delete.number, "labels verified before delete")
  // Second stop: Pod already gone, no delete, not an error.
  @fs.remove(join_path(fake.state, "pod.json")) catch {
    _ => ()
  }
  match launcher.stop(handle) {
    Ok(_) => ()
    Err(error) => fail("second stop must be idempotent: \{error}")
  }
  @debug.assert_eq(calls_with(fake, "delete").length(), 1)
  // A Pod without our labels is never deleted.
  write_state(
    fake,
    "pod.json",
    foreign_pod_json("stop-check", "\"phase\":\"Running\""),
  )
  match launcher.stop(handle) {
    Ok(_) => fail("foreign Pod must not be deleted")
    Err(error) =>
      check(
        error.contains("labels") || error.contains("another controller"),
        "label refusal: \{error}",
      )
  }
  @debug.assert_eq(calls_with(fake, "delete").length(), 1)
  // Delete failure is an error.
  write_state(
    fake,
    "pod.json",
    managed_pod_json("stop-check", "\"phase\":\"Running\""),
  )
  write_state(fake, "delete-fails", "")
  match launcher.stop(handle) {
    Ok(_) => fail("delete failure must be reported")
    Err(error) =>
      check(error.contains("could not delete Pod"), "delete error: \{error}")
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s diagnose: kubelet evidence and bounded events, best-effort on errors" {
  let fake = install_kubectl("limes-launcher-k8s-diagnose")
  let key = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  settings.api_base = Some("http://magpie.limes.svc.cluster.local:8080/v1")
  settings.api_style = Some("openai")
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let spec = SessionSpec::new("tidy the build")
  spec.session = Some("diag-k8s")
  match launcher.start(spec) {
    Ok(_) => ()
    Err(error) => fail("start failed: \{error}")
  }
  let handle = match handle_for_backend("diag-k8s", "k8s") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let pod = k8s_pod_for("diag-k8s")
  write_state(
    fake,
    "pod.json",
    "{\"metadata\":{\"name\":\"\{pod}\",\"labels\":{\"app.kubernetes.io/name\":\"limes\",\"limes/managed-by\":\"console\",\"limes/session\":\"diag-k8s\"}},\"spec\":{\"containers\":[{\"name\":\"gateway\",\"env\":[{\"name\":\"LIMES_API_KEY\",\"value\":\"\{key}\"}]}]},\"status\":{\"phase\":\"Failed\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":1,\"reason\":\"Error\",\"message\":\"agent command failed\"}}},{\"name\":\"gateway\",\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\",\"message\":\"back-off\"}}}]}}",
  )
  let mut events = ""
  for index in 0..<12 {
    let padded = if index < 10 {
      "0" + index.to_string()
    } else {
      index.to_string()
    }
    events = events +
      "{\"type\":\"Warning\",\"reason\":\"Reason\{index}\",\"message\":\"event message \{index}\",\"lastTimestamp\":\"2026-12-15T06:\{padded}:00Z\",\"involvedObject\":{\"kind\":\"Pod\",\"name\":\"\{pod}\"}},"
  }
  events = events +
    "{\"type\":\"Warning\",\"reason\":\"Other\",\"message\":\"an unrelated Pod event\",\"lastTimestamp\":\"2026-12-15T06:59:00Z\",\"involvedObject\":{\"kind\":\"Pod\",\"name\":\"limes-other\"}}"
  write_state(fake, "events.json", "{\"items\":[\{events}]}")
  let diagnostics = match launcher.diagnose(handle) {
    Ok(Some(value)) => value
    Ok(None) => fail("failed Pod must yield diagnostics")
    Err(error) => fail(error)
  }
  @debug.assert_eq(diagnostics.phase, Some("Failed"))
  @debug.assert_eq(diagnostics.exit_code, None)
  @debug.assert_eq(diagnostics.containers.length(), 2)
  @debug.assert_eq(diagnostics.containers[0].name, "agent")
  @debug.assert_eq(diagnostics.containers[0].reason, Some("Error"))
  @debug.assert_eq(diagnostics.containers[0].exit_code, Some(1))
  @debug.assert_eq(diagnostics.containers[1].name, "gateway")
  @debug.assert_eq(diagnostics.containers[1].state, "waiting")
  @debug.assert_eq(diagnostics.containers[1].reason, Some("CrashLoopBackOff"))
  @debug.assert_eq(diagnostics.events.length(), diagnostic_events_limit)
  @debug.assert_eq(diagnostics.events[0].reason, "Reason2")
  @debug.assert_eq(
    diagnostics.events[diagnostics.events.length() - 1].reason,
    "Reason11",
  )
  let rendered = diagnostics.to_json().stringify()
  for
    forbidden in [
      key, "LIMES_API_KEY", "secretKeyRef", "limes-credentials", "\"spec\"", "limes:test",
      "an unrelated Pod event",
    ] {
    check(!rendered.contains(forbidden), "diagnostics leaked \{forbidden}")
  }
  // The events query is scoped to the Pod, timed, and never carries the key.
  let all = invocations(fake)
  let event_calls : Array[Invocation] = []
  for call in all {
    if has_arg(call, "events") {
      event_calls.push(call)
    }
  }
  @debug.assert_eq(event_calls.length(), 1)
  let event_call = event_calls[0]
  check(
    has_arg(
      event_call,
      "--field-selector=involvedObject.kind=Pod,involvedObject.name=\{pod}",
    ),
    "events scoped to the Pod",
  )
  let mut has_timeout = false
  for arg in event_call.args {
    if arg.has_prefix("--request-timeout=") {
      has_timeout = true
    }
  }
  check(has_timeout, "events query carries a request timeout")
  check(!event_call.key_in_env, "events kubectl has no key")
  for call in all {
    check(!contains(call.args.join(" "), key), "key never in kubectl argv")
  }
  // Best-effort: missing Pod -> None; kubectl failure -> None; foreign Pod -> None.
  @fs.remove(join_path(fake.state, "pod.json")) catch {
    _ => ()
  }
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("missing Pod has no diagnostics")
    Err(error) => fail("missing Pod must not error: \{error}")
  }
  write_state(fake, "get-fails", "")
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("failing kubectl has no diagnostics")
    Err(error) => fail("failing kubectl must not error: \{error}")
  }
  @fs.remove(join_path(fake.state, "get-fails")) catch {
    _ => ()
  }
  write_state(
    fake,
    "pod.json",
    foreign_pod_json("diag-k8s", "\"phase\":\"Failed\""),
  )
  match launcher.diagnose(handle) {
    Ok(None) => ()
    Ok(Some(_)) => fail("foreign Pod has no diagnostics")
    Err(error) => fail("foreign Pod must not error: \{error}")
  }
  // Events query failure keeps the Pod/container evidence and has empty events.
  write_state(
    fake,
    "pod.json",
    managed_pod_json(
      "diag-k8s", "\"phase\":\"Failed\",\"containerStatuses\":[{\"name\":\"agent\",\"state\":{\"terminated\":{\"exitCode\":1,\"reason\":\"Error\"}}}]",
    ),
  )
  write_state(fake, "events-fails", "")
  match launcher.diagnose(handle) {
    Ok(Some(value)) => {
      @debug.assert_eq(value.phase, Some("Failed"))
      @debug.assert_eq(value.containers.length(), 1)
      @debug.assert_eq(value.containers[0].reason, Some("Error"))
      @debug.assert_eq(value.events.length(), 0)
    }
    Ok(None) => fail("events failure must keep Pod evidence")
    Err(error) => fail(error)
  }
  cleanup(fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s human PVC: creates subPath dir, records claim, mounts shared claim; failure blocks create" {
  let fake = install_kubectl("limes-launcher-k8s-human")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  settings.human_pvc = Some("limes-human")
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let spec = SessionSpec::new("talk to me")
  spec.session = Some("human-pod-1")
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  let id = handle.session
  let human_dir = join_path(join_path(home, "human"), id)
  check(
    @fs.exists(human_dir),
    "the launcher creates the subPath directory before create",
  )
  let create = calls_with(fake, "create")[0]
  let manifest = parse_json(stdin_text(fake, create.number))
  let containers = k8s_manifest_containers(manifest)
  let agent = k8s_container(containers, "agent")
  let gateway = k8s_container(containers, "gateway")
  let mut human_mount : Json? = None
  match json_get(agent, "volumeMounts") {
    Some(value) =>
      match json_array(value) {
        Some(mounts) =>
          for mount in mounts {
            if json_get_string(mount, "name") == Some("human") {
              human_mount = Some(mount)
            }
          }
        None => fail("agent mounts not array")
      }
    None => fail("agent has no mounts")
  }
  let human_mount = match human_mount {
    Some(value) => value
    None => fail("agent has no human mount")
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
  @debug.assert_eq(json_get_string(human_mount, "subPath"), Some(id))
  let volumes = k8s_manifest_volumes(manifest)
  @debug.assert_eq(
    json_path_string(k8s_volume(volumes, "human"), [
      "persistentVolumeClaim", "claimName",
    ]),
    Some("limes-human"),
  )
  // The gateway never mounts the human channel.
  let gateway_mounts = match json_get(gateway, "volumeMounts") {
    Some(value) =>
      match json_array(value) {
        Some(items) => items
        None => fail("gateway mounts not array")
      }
    None => fail("gateway has no mounts")
  }
  for mount in gateway_mounts {
    check(
      json_get_string(mount, "name") != Some("human"),
      "gateway must not mount human",
    )
  }
  let record = match read_launch(home, id) {
    Ok(Some(value)) => value
    Ok(None) => fail("record missing")
    Err(error) => fail(error)
  }
  @debug.assert_eq(record.human_claim, Some("limes-human"))
  @debug.assert_eq(record.stopped_at, None)
  // A file where the human root must be makes the directory creation fail before create.
  let blocked_fake = install_kubectl("limes-launcher-k8s-human-blocked")
  let _ = write_key(blocked_fake)
  let blocked_home = new_home(blocked_fake, "home")
  @fs.write_text(join_path(blocked_home, "human"), "not a directory")
  let blocked = k8s_settings(blocked_fake)
  blocked.human_pvc = Some("limes-human")
  let blocked_launcher = match K8sLauncher::new(blocked, blocked_home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let blocked_spec = SessionSpec::new("cannot mount")
  blocked_spec.session = Some("blocked-human-1")
  let error = match blocked_launcher.start(blocked_spec) {
    Ok(_) => fail("blocked human directory must fail the launch")
    Err(error) => error
  }
  check(error.contains("human channel directory"), "human dir error: \{error}")
  check(
    error.contains("LIMES_LAUNCHER_HUMAN_PVC"),
    "names the variable: \{error}",
  )
  @debug.assert_eq(calls_with(blocked_fake, "create").length(), 0)
  @debug.assert_eq(db_launch_lines(blocked_home).length(), 0)
  check(
    !@fs.exists(join_path(blocked_home, "launches.jsonl")),
    "no legacy launches.jsonl for failed human setup",
  )
  cleanup(fake.root)
  cleanup(blocked_fake.root)
}

///|
#cfg(not(platform="windows"))
async test "k8s state PVC: creates the workspaces/<session> subPath dir for a plain session; failure blocks create" {
  let fake = install_kubectl("limes-launcher-k8s-state")
  let _ = write_key(fake)
  let home = new_home(fake, "home")
  let settings = k8s_settings(fake)
  settings.state_pvc = Some("limes-state")
  let launcher = match K8sLauncher::new(settings, home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let spec = SessionSpec::new("plain session with a state claim")
  spec.session = Some("plain-pod-1")
  let handle = match launcher.start(spec) {
    Ok(value) => value
    Err(error) => fail("start failed: \{error}")
  }
  let id = handle.session
  let seed_dir = join_path(join_path(home, "workspaces"), id)
  check(
    @fs.exists(seed_dir),
    "the launcher creates workspaces/<session> before create even with no sources",
  )
  let create = calls_with(fake, "create")[0]
  let manifest = parse_json(stdin_text(fake, create.number))
  let containers = k8s_manifest_containers(manifest)
  let agent = k8s_container(containers, "agent")
  let mut workspace_mount : Json? = None
  match json_get(agent, "volumeMounts") {
    Some(value) =>
      match json_array(value) {
        Some(mounts) =>
          for mount in mounts {
            if json_get_string(mount, "name") == Some("workspace") {
              workspace_mount = Some(mount)
            }
          }
        None => fail("agent mounts not array")
      }
    None => fail("agent has no mounts")
  }
  let workspace_mount = match workspace_mount {
    Some(value) => value
    None => fail("agent has no workspace mount")
  }
  @debug.assert_eq(
    json_get_string(workspace_mount, "subPath"),
    Some("workspaces/" + id),
  )
  @debug.assert_eq(
    json_bool(
      match json_get(workspace_mount, "readOnly") {
        Some(v) => v
        None => Json::null()
      },
    ),
    Some(true),
  )
  // A file where the workspaces root must be makes the directory creation fail before create.
  let blocked_fake = install_kubectl("limes-launcher-k8s-state-blocked")
  let _ = write_key(blocked_fake)
  let blocked_home = new_home(blocked_fake, "home")
  @fs.write_text(join_path(blocked_home, "workspaces"), "not a directory")
  let blocked = k8s_settings(blocked_fake)
  blocked.state_pvc = Some("limes-state")
  let blocked_launcher = match K8sLauncher::new(blocked, blocked_home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  let blocked_spec = SessionSpec::new("cannot mount workspace")
  blocked_spec.session = Some("blocked-state-1")
  let error = match blocked_launcher.start(blocked_spec) {
    Ok(_) => fail("blocked workspace directory must fail the launch")
    Err(error) => error
  }
  check(
    error.contains("workspace seed directory"),
    "workspace seed dir error: \{error}",
  )
  check(
    error.contains("LIMES_LAUNCHER_STATE_PVC"),
    "names the variable: \{error}",
  )
  @debug.assert_eq(calls_with(blocked_fake, "create").length(), 0)
  @debug.assert_eq(db_launch_lines(blocked_home).length(), 0)
  cleanup(fake.root)
  cleanup(blocked_fake.root)
}
