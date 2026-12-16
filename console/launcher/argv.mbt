///|
/// Pure command-construction helpers: the exact argv, environment entries and bind
/// mounts a local launch (podman/docker/kiri) and a Pod manifest share. Keeping these
/// plain functions lets tests and setup preflight inspect them without running a runtime.

///|
/// `LIMES_MAX_COST` as Rust's `f64` Display spells it: `2` for 2.0, `1.5` for 1.5.
pub fn format_cost(value : Double) -> String {
  if value == value.to_int64().to_double() {
    value.to_int64().to_string()
  } else {
    value.to_string()
  }
}

///|
/// The gateway container's environment, shared by both launch backends. `key` is how
/// the backend supplies the provider key: local inherits it from the runtime child's
/// environment (the argv carries the name only), while a Pod inlines it or references
/// a Secret.
pub fn gateway_environment(
  settings : LauncherSettings,
  spec : SessionSpec,
  key : EnvValue,
) -> Array[Env] {
  let env : Array[Env] = [
    Env::{ name: gateway_key_var, value: key, },
    Env::{
      name: "LIMES_GATEWAY_LISTEN",
      value: EnvValue::Literal("127.0.0.1:\{gateway_port}"),
    },
  ]
  match settings.api_base {
    Some(base) =>
      env.push(Env::{ name: "LIMES_API_BASE", value: EnvValue::Literal(base), })
    None => ()
  }
  match settings.api_style {
    Some(style) =>
      env.push(Env::{
        name: "LIMES_API_STYLE",
        value: EnvValue::Literal(style),
      })
    None => ()
  }
  match spec.owner {
    Some(owner) =>
      env.push(Env::{ name: ledger_owner_var, value: EnvValue::Literal(owner), })
    None => ()
  }
  env
}

///|
/// The agent's environment, assembled separately from the gateway's so a key cannot leak
/// in. It never contains the provider key, the ledger owner, a wire style or a provider
/// API base: the agent only knows its loopback gateway.
pub fn agent_environment(spec : SessionSpec) -> Array[(String, String)] {
  let env : Array[(String, String)] = [
    ("LIMES_LLM_PROXY", "1"),
    ("LIMES_API_BASE", "http://127.0.0.1:\{gateway_port}/v1"),
    ("LIMES_HOME", state_root_in_container),
    ("LIMES_WORKDIR", workdir_in_container),
    ("LIMES_EPHEMERAL", "1"),
    ("LIMES_HUMAN_DIR", human_root_in_container),
  ]
  match spec.model {
    Some(model) => {
      let trimmed = model.trim().to_owned()
      if trimmed.length() > 0 {
        env.push(("LIMES_MODEL", trimmed))
      }
    }
    None => ()
  }
  match spec.max_cost_usd {
    Some(cost) => env.push(("LIMES_MAX_COST", format_cost(cost)))
    None => ()
  }
  env
}

///|
/// Whether this runtime profile is known to accept `--user`. Podman and Docker do.
/// Kiri's flag support is unverified in this environment, so its argv omits `--user`
/// (documented in README.md); flip this predicate when Kiri confirms the flag.
pub fn profile_supports_user(profile : RuntimeProfile) -> Bool {
  match profile {
    RuntimeProfile::Podman | RuntimeProfile::Docker => true
    RuntimeProfile::Kiri => false
  }
}

///|
/// The hardening every session container gets. Podman uses `--userns=keep-id` and
/// the bare `no-new-privileges` security option; Docker and Kiri do not support
/// `--userns=keep-id` and spell the security option `no-new-privileges:true`.
pub fn hardening_arguments(profile : RuntimeProfile) -> Array[String] {
  let args : Array[String] = []
  match profile {
    RuntimeProfile::Podman => args.push("--userns=keep-id")
    RuntimeProfile::Docker | RuntimeProfile::Kiri => ()
  }
  args.push("--cap-drop=ALL")
  args.push("--security-opt")
  match profile {
    RuntimeProfile::Podman => args.push("no-new-privileges")
    RuntimeProfile::Docker | RuntimeProfile::Kiri =>
      args.push("no-new-privileges:true")
  }
  args.push("--pids-limit=256")
  args.push("--memory=1g")
  args.push("--cpus=1")
  args.push("--read-only")
  args.push("--tmpfs")
  args.push("/tmp:rw,size=64m")
  args
}

///|
/// The ownership labels every managed container/Pod carries. `label_value` is the
/// DNS-safe session label value (`session_label_value(session)`).
pub fn local_label_arguments(label_value : String) -> Array[String] {
  [
    "--label",
    "\{app_name_label}=\{app_name}",
    "--label",
    "\{session_label}=\{label_value}",
    "--label",
    "\{managed_by_label}=\{managed_by}",
  ]
}

///|
/// The agent container argv: run -d, hardening, labels, the seed/state/human mounts,
/// model knobs, then `<image> run --session <id> <task>`. The workspace is a
/// read-only seed and the session's own state directory is the one writable mount.
pub fn local_agent_arguments(
  settings : LauncherSettings,
  session : String,
  workspace : String,
  home : String,
  state_dir : String,
  human : String,
  ephemeral : String,
  spec : SessionSpec,
  name : String,
  label_value : String,
  selinux : Bool,
) -> Array[String] {
  let args : Array[String] = ["run", "-d", "--name", name]
  if profile_supports_user(settings.profile) {
    args.push("--user")
    args.push(settings.user)
  }
  for item in hardening_arguments(settings.profile) {
    args.push(item)
  }
  for item in local_label_arguments(label_value) {
    args.push(item)
  }
  args.push("-v")
  args.push(bind_mount(workspace, workdir_in_container, true, selinux))
  args.push("-v")
  args.push(bind_mount(home, state_root_in_container, true, selinux))
  args.push("-v")
  args.push(
    bind_mount(
      state_dir,
      "\{state_root_in_container}/sessions/\{session}",
      false,
      selinux,
    ),
  )
  args.push("-v")
  args.push(
    bind_mount(
      ephemeral,
      "\{state_root_in_container}/ephemeral/\{session}",
      false,
      selinux,
    ),
  )
  args.push("-v")
  args.push(bind_mount(human, human_root_in_container, true, selinux))
  for entry in agent_environment(spec) {
    let (name, value) = entry
    args.push("-e")
    args.push("\{name}=\{value}")
  }
  args.push(settings.image)
  args.push("run")
  args.push("--session")
  args.push(session)
  args.push(spec.task)
  args
}

///|
/// Render gateway environment entries as podman/docker/kiri `-e` arguments. A literal
/// becomes `-e NAME=value`; an inherited one becomes `-e NAME`, so the runtime takes
/// the value from its own child environment and the key never reaches argv.
pub fn podman_env_arguments(env : Array[Env]) -> Array[String] {
  let args : Array[String] = []
  for entry in env {
    args.push("-e")
    match entry.value {
      EnvValue::Literal(value) => args.push("\{entry.name}=\{value}")
      EnvValue::Inherited | EnvValue::Secret(_) => args.push(entry.name)
    }
  }
  args
}

///|
/// The gateway container argv: hardened, in the agent's network namespace, with the
/// shared gateway environment (the key by name only), and the gateway entrypoint.
/// It does not mount the workspace, the state volume or the human channel.
pub fn local_gateway_arguments(
  settings : LauncherSettings,
  name : String,
  agent : String,
  spec : SessionSpec,
  label_value : String,
) -> Array[String] {
  let args : Array[String] = ["run", "-d", "--name", name]
  for item in hardening_arguments(settings.profile) {
    args.push(item)
  }
  for item in local_label_arguments(label_value) {
    args.push(item)
  }
  args.push("--network=container:\{agent}")
  for
    item in podman_env_arguments(
      gateway_environment(settings, spec, EnvValue::Inherited),
    ) {
    args.push(item)
  }
  args.push("--entrypoint")
  args.push(gateway_entrypoint)
  args.push(settings.image)
  args
}

///|
/// `inspect <name>`: one full JSON inspect used for existence preflight, status and
/// label-validated stop. Never carries a key.
pub fn inspect_arguments(name : String) -> Array[String] {
  ["inspect", name]
}

///|
/// The compatibility fallback for a runtime that answers plain `true`/`false` to
/// `inspect`: ask for the exit code separately, as the Rust launcher did.
pub fn inspect_exit_code_arguments(name : String) -> Array[String] {
  ["inspect", "--format", "{{.State.ExitCode}}", name]
}

///|
/// `rm -f <id>...`: remove exactly the IDs this console started.
pub fn remove_arguments(ids : Array[String]) -> Array[String] {
  let args : Array[String] = ["rm", "-f"]
  for id in ids {
    args.push(id)
  }
  args
}

///|
pub fn image_inspect_arguments(image : String) -> Array[String] {
  ["image", "inspect", image]
}

///|
pub fn image_pull_arguments(image : String) -> Array[String] {
  ["pull", image]
}
