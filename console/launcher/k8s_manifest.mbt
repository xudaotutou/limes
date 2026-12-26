///|
/// The session Pod manifest: plain JSON for `kubectl create -f -`, agent container
/// first and gateway sidecar second. The shape follows the Rust launcher and
/// `deploy/kubernetes.yaml`; the provider key is in the gateway container's
/// environment only (inline value or a Secret reference), never in the agent's.

///|
pub fn env_pair(name : String, value : String) -> Json {
  Json::object({ "name": Json::string(name), "value": Json::string(value) })
}

///|
/// Render gateway environment entries as a Pod container's `env` array. A Secret
/// reference becomes `secretKeyRef`; an inherited value has no Kubernetes equivalent
/// and is an internal error (the Kubernetes backend always supplies inline or Secret).
fn pod_env(env : Array[Env]) -> Result[Array[Json], String] {
  let entries : Array[Json] = []
  for entry in env {
    match entry.value {
      EnvValue::Literal(value) => entries.push(env_pair(entry.name, value))
      EnvValue::Secret(secret) =>
        entries.push(
          Json::object({
            "name": Json::string(entry.name),
            "valueFrom": Json::object({
              "secretKeyRef": Json::object({
                "name": Json::string(secret),
                "key": Json::string(key_secret_field),
              }),
            }),
          }),
        )
      EnvValue::Inherited =>
        return Err(
          "internal: \{entry.name} cannot be inherited from the console's environment into a Pod spec; the Kubernetes backend supplies the gateway key inline or from a Secret",
        )
    }
  }
  Ok(entries)
}

///|
/// A volume that survives the Pod when a claim is configured, and an `emptyDir`
/// otherwise.
fn durable_volume(name : String, claim : String?) -> Json {
  match claim {
    Some(claim) =>
      Json::object({
        "name": Json::string(name),
        "persistentVolumeClaim": Json::object({
          "claimName": Json::string(claim),
        }),
      })
    None =>
      Json::object({
        "name": Json::string(name),
        "emptyDir": Json::empty_object(),
      })
  }
}

///|
/// A read-only volume for discovery data: a ConfigMap when one is configured, else
/// an `emptyDir`.
fn read_only_volume(name : String, config_map : String?) -> Json {
  match config_map {
    Some(config_map) =>
      Json::object({
        "name": Json::string(name),
        "configMap": Json::object({ "name": Json::string(config_map) }),
      })
    None =>
      Json::object({
        "name": Json::string(name),
        "emptyDir": Json::empty_object(),
      })
  }
}

///|
/// The hardening every session container gets, in Kubernetes terms.
fn container_security_context() -> Json {
  Json::object({
    "runAsNonRoot": Json::boolean(true),
    "runAsUser": json_int(1000),
    "allowPrivilegeEscalation": Json::boolean(false),
    "readOnlyRootFilesystem": Json::boolean(true),
    "capabilities": Json::object({ "drop": Json::array([Json::string("ALL")]) }),
    "seccompProfile": Json::object({ "type": Json::string("RuntimeDefault") }),
  })
}

///|
fn json_object_map(pairs : Array[(String, Json)]) -> Json {
  let map : Map[String, Json] = Map([])
  for pair in pairs {
    let (key, value) = pair
    map.set(key, value)
  }
  Json::object(map)
}

///|
/// Build the Pod spec a session runs as. Validates the session id before deriving any
/// Kubernetes name.
pub fn pod_manifest(
  settings : LauncherSettings,
  session : String,
  spec : SessionSpec,
  key : GatewayKeySource,
) -> Result[Json, String] {
  // Kubernetes has no continuation: a Pod is its own lifecycle and the console's
  // `continue_session` refuses K8s. Refuse an accidental `resume` instead of silently
  // dropping it or starting a fresh Pod that looks like a continuation.
  if spec.resume {
    return Err(
      "continuing a finished session is not supported by the Kubernetes launcher",
    )
  }
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: \{error}")
    Ok(_) => ()
  }
  let pod = match pod_name(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let label_value = match session_label_value(session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let key_env = match key {
    GatewayKeySource::Inline(value) => EnvValue::Literal(value)
    GatewayKeySource::Secret(name) => EnvValue::Secret(name)
  }
  let gateway_env = match
    pod_env(gateway_environment(settings, spec, key_env, session)) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  gateway_env.push(env_pair("LIMES_GATEWAY_EXIT_FILE", "/session/agent.done"))
  gateway_env.push(env_pair("LIMES_AUDIT_FILE", "/audit/usage.jsonl"))

  let agent_env : Array[Json] = [
    env_pair("LIMES_LLM_PROXY", "1"),
    env_pair("LIMES_API_BASE", "http://127.0.0.1:\{gateway_port}/v1"),
    env_pair("LIMES_HOME", state_root_in_container),
    env_pair("LIMES_WORKDIR", workdir_in_container),
    env_pair("LIMES_SKILLS", "/skills"),
    env_pair(
      "LIMES_MCP_CATALOG",
      state_root_in_container + "/mcp/catalogs/" + session + ".json",
    ),
    env_pair("LIMES_DONE_FILE", "/session/agent.done"),
    env_pair("LIMES_EPHEMERAL", "1"),
    env_pair("LIMES_HUMAN_DIR", human_root_in_container),
  ]
  match spec.model {
    Some(model) => {
      let trimmed = model.trim().to_owned()
      if trimmed.length() > 0 {
        agent_env.push(env_pair("LIMES_MODEL", trimmed))
      }
    }
    None => ()
  }
  match spec.max_cost_usd {
    Some(cost) => agent_env.push(env_pair("LIMES_MAX_COST", format_cost(cost)))
    None => ()
  }
  if spec.session_token.length() > 0 {
    agent_env.push(env_pair("LIMES_MCP_SESSION_TOKEN", spec.session_token))
  }
  agent_env.push(
    env_pair("LIMES_TOOL_GRANTS", spec.grants.to_json().stringify()),
  )
  agent_env.push(
    env_pair("LIMES_ALLOW_SHELL", if spec.grants.shell { "1" } else { "0" }),
  )
  agent_env.push(
    env_pair("LIMES_ALLOW_FORGE", if spec.grants.forge { "1" } else { "0" }),
  )
  agent_env.push(
    env_pair("LIMES_ALLOW_NETWORK", if spec.grants.network { "1" } else { "0" }),
  )

  let human_mount = match settings.human_pvc {
    Some(_) =>
      Json::object({
        "name": Json::string("human"),
        "mountPath": Json::string(human_root_in_container),
        "readOnly": Json::boolean(true),
        "subPath": Json::string(session),
      })
    None =>
      Json::object({
        "name": Json::string("human"),
        "mountPath": Json::string(human_root_in_container),
        "readOnly": Json::boolean(true),
      })
  }
  // With the shared session-state claim, the workspace seed is the claim's
  // `workspaces/<session>` directory mounted read-only at /work. Without a claim the
  // Pod keeps its own emptyDir workspace.
  let workspace_mount = match settings.state_pvc {
    Some(_) =>
      Json::object({
        "name": Json::string("workspace"),
        "mountPath": Json::string(workdir_in_container),
        "readOnly": Json::boolean(true),
        "subPath": Json::string("workspaces/" + session),
      })
    None =>
      Json::object({
        "name": Json::string("workspace"),
        "mountPath": Json::string(workdir_in_container),
        "readOnly": Json::boolean(true),
      })
  }
  let security = container_security_context()
  let agent_command : Array[Json] = [
    Json::string(agent_entrypoint),
    Json::string("run"),
    Json::string("--session"),
    Json::string(session),
    Json::string(spec.task),
  ]
  let agent_mounts : Array[Json] = [
    workspace_mount,
    Json::object({
      "name": Json::string("state"),
      "mountPath": Json::string(state_root_in_container),
    }),
    human_mount,
    Json::object({
      "name": Json::string("tmp"),
      "mountPath": Json::string("/tmp"),
    }),
    Json::object({
      "name": Json::string("session"),
      "mountPath": Json::string("/session"),
    }),
    Json::object({
      "name": Json::string("skills"),
      "mountPath": Json::string("/skills"),
      "readOnly": Json::boolean(true),
    }),
    Json::object({
      "name": Json::string("mcp"),
      "mountPath": Json::string("/mcp"),
      "readOnly": Json::boolean(true),
    }),
  ]
  let agent = json_object_map([
    ("name", Json::string(agent_container)),
    ("image", Json::string(settings.image)),
    ("imagePullPolicy", Json::string(settings.image_pull_policy)),
    ("command", Json::array(agent_command)),
    ("env", Json::array(agent_env)),
    ("securityContext", security),
    (
      "resources",
      Json::object({
        "requests": Json::object({
          "cpu": Json::string(settings.cpu_request),
          "memory": Json::string(settings.memory_request),
        }),
        "limits": Json::object({
          "cpu": Json::string(settings.cpu_limit),
          "memory": Json::string(settings.memory_limit),
        }),
      }),
    ),
    ("volumeMounts", Json::array(agent_mounts)),
  ])

  let gateway_mounts : Array[Json] = [
    Json::object({
      "name": Json::string("tmp"),
      "mountPath": Json::string("/tmp"),
    }),
    Json::object({
      "name": Json::string("session"),
      "mountPath": Json::string("/session"),
    }),
    Json::object({
      "name": Json::string("audit"),
      "mountPath": Json::string("/audit"),
    }),
  ]
  let gateway = json_object_map([
    ("name", Json::string(gateway_container)),
    ("image", Json::string(settings.image)),
    ("imagePullPolicy", Json::string(settings.image_pull_policy)),
    ("command", Json::array([Json::string(gateway_entrypoint)])),
    ("env", Json::array(gateway_env)),
    ("securityContext", security),
    (
      "resources",
      Json::object({
        "requests": Json::object({
          "cpu": Json::string("50m"),
          "memory": Json::string("32Mi"),
        }),
        "limits": Json::object({
          "cpu": Json::string("250m"),
          "memory": Json::string("128Mi"),
        }),
      }),
    ),
    ("volumeMounts", Json::array(gateway_mounts)),
  ])

  let volumes : Array[Json] = [
    durable_volume("workspace", settings.state_pvc),
    durable_volume("state", settings.state_pvc),
    Json::object({
      "name": Json::string("tmp"),
      "emptyDir": Json::empty_object(),
    }),
    Json::object({
      "name": Json::string("session"),
      "emptyDir": Json::empty_object(),
    }),
    durable_volume("audit", settings.audit_pvc),
    durable_volume("human", settings.human_pvc),
    read_only_volume("skills", settings.skills_config_map),
    read_only_volume("mcp", settings.mcp_config_map),
  ]

  let labels : Map[String, Json] = Map([])
  labels.set(app_name_label, Json::string(app_name))
  labels.set(session_label, Json::string(label_value))
  labels.set(managed_by_label, Json::string(managed_by))
  Ok(
    Json::object({
      "apiVersion": Json::string("v1"),
      "kind": Json::string("Pod"),
      "metadata": Json::object({
        "name": Json::string(pod),
        "labels": Json::object(labels),
      }),
      "spec": Json::object({
        "restartPolicy": Json::string("Never"),
        "shareProcessNamespace": Json::boolean(false),
        "automountServiceAccountToken": Json::boolean(false),
        "securityContext": Json::object({
          "runAsNonRoot": Json::boolean(true),
          "runAsUser": json_int(1000),
          "runAsGroup": json_int(1000),
          "fsGroup": json_int(1000),
          "seccompProfile": Json::object({
            "type": Json::string("RuntimeDefault"),
          }),
        }),
        "containers": Json::array([agent, gateway]),
        "volumes": Json::array(volumes),
      }),
    }),
  )
}
