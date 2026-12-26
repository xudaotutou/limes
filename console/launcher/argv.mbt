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
  session_id : String,
) -> Array[Env] {
  let env : Array[Env] = []
  if !settings.provider_lease {
    env.push(Env::{ name: gateway_key_var, value: key, })
  }
  env.push(Env::{
    name: "LIMES_GATEWAY_LISTEN",
    value: EnvValue::Literal("127.0.0.1:\{gateway_port}"),
  })
  if settings.provider_lease {
    env.push(Env::{
      name: "LIMES_PROVIDER_LEASE",
      value: EnvValue::Literal("1"),
    })
  } else {
    match settings.api_base {
      Some(base) =>
        env.push(Env::{
          name: "LIMES_API_BASE",
          value: EnvValue::Literal(base),
        })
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
  }
  match spec.owner {
    Some(owner) =>
      env.push(Env::{ name: ledger_owner_var, value: EnvValue::Literal(owner), })
    None => ()
  }
  if spec.session_token.length() > 0 {
    env.push(Env::{
      name: "LIMES_MCP_SESSION_TOKEN",
      value: EnvValue::Literal(spec.session_token),
    })
  }
  env.push(Env::{
    name: "LIMES_SESSION_ID",
    value: EnvValue::Literal(session_id),
  })
  match settings.mcp_internal_url {
    Some(url) =>
      env.push(Env::{
        name: "LIMES_CONSOLE_INTERNAL_URL",
        value: EnvValue::Literal(url),
      })
    None => ()
  }
  match settings.mcp_internal_token {
    Some(token) =>
      env.push(Env::{
        name: "LIMES_CONSOLE_INTERNAL_TOKEN",
        value: EnvValue::Literal(token),
      })
    None => ()
  }
  env
}

///|
/// The agent's environment, assembled separately from the gateway's so a key cannot leak
/// in. It never contains the provider key, the ledger owner, a wire style or a provider
/// API base: the agent only knows its loopback gateway.
pub fn agent_environment(
  spec : SessionSpec,
  session : String,
) -> Array[(String, String)] {
  let env : Array[(String, String)] = [
    ("LIMES_LLM_PROXY", "1"),
    ("LIMES_API_BASE", "http://127.0.0.1:\{gateway_port}/v1"),
    ("LIMES_HOME", state_root_in_container),
    ("LIMES_WORKDIR", workdir_in_container),
    ("LIMES_EPHEMERAL", "1"),
    ("LIMES_HUMAN_DIR", human_root_in_container),
    ("LIMES_SKILLS", skills_root_in_container),
    (
      "LIMES_MCP_CATALOG",
      state_root_in_container + "/mcp/catalogs/" + session + ".json",
    ),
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
  if spec.session_token.length() > 0 {
    env.push(("LIMES_MCP_SESSION_TOKEN", spec.session_token))
  }
  env.push(("LIMES_TOOL_GRANTS", spec.grants.to_json().stringify()))
  env.push(("LIMES_ALLOW_SHELL", if spec.grants.shell { "1" } else { "0" }))
  env.push(("LIMES_ALLOW_FORGE", if spec.grants.forge { "1" } else { "0" }))
  env.push(("LIMES_ALLOW_NETWORK", if spec.grants.network { "1" } else { "0" }))
  env
}

///|
/// Whether this runtime profile accepts `--user`. Podman and Docker do, and Kiri 0.3.3
/// does: `kiri run --rm --user 0:0 ...` and `--user 1000:1000 ...` both run the image
/// with that user. Kiri remains a root-equivalent runtime (its containers are not a strong
/// security boundary); passing `--user` selects the container process's uid, it does not
/// make Kiri trustworthy.
pub fn profile_supports_user(profile : RuntimeProfile) -> Bool {
  match profile {
    RuntimeProfile::Podman | RuntimeProfile::Docker | RuntimeProfile::Kiri =>
      true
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
  args.push("-v")
  args.push(
    bind_mount(
      join_path(home, "skills"),
      skills_root_in_container,
      true,
      selinux,
    ),
  )
  for entry in agent_environment(spec, session) {
    let (name, value) = entry
    args.push("-e")
    args.push("\{name}=\{value}")
  }
  args.push(settings.image)
  args.push("run")
  args.push("--session")
  args.push(session)
  // Person-initiated continuation only (`SessionSpec.resume`). The host builds the durable
  // recovery briefing for the existing session and includes the new task; nothing here
  // resumes a session automatically.
  if spec.resume {
    args.push("--resume")
  }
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
/// How the local launcher turns the host audit file into the gateway's /audit mount and
/// `LIMES_AUDIT_FILE`. The parent directory is the mount unit (so the gateway can create
/// the ledger file under a read-only root), and the container path always lives under
/// /audit with the host basename so the console reads back exactly the file the gateway
/// appends to. Refuses a relative path and a filesystem/drive root; the caller resolves
/// relative host paths against its working directory and checks that the mount does not
/// expose the console home.
pub fn audit_mount(
  host_audit_file : String,
  platform : String,
) -> Result[AuditMount, String] {
  let raw = strip_windows_extended_prefix(host_audit_file.trim().to_owned())
  if raw.length() == 0 {
    return Err(
      "\{audit_file_var} is empty. Point it at a ledger file (the default is <home>/audit/usage.jsonl) or leave it unset to use that default.",
    )
  }
  if !is_absolute_path(raw, platform) {
    return Err(
      "\{audit_file_var} must be an absolute host path for a local launch, got \{debug_quote(raw)}; the launcher bind-mounts the ledger's directory into the gateway container at \{audit_root_in_container}.",
    )
  }
  let base = path_basename(raw, platform)
  if base.length() == 0 || base == "." || base == ".." {
    return Err(
      "\{audit_file_var} must name a ledger file, not a directory: \{debug_quote(raw)}. The launcher mounts the file's directory at \{audit_root_in_container} and sets \{audit_file_var}=\{audit_root_in_container}/<file>.",
    )
  }
  let parent = match path_parent(raw, platform) {
    Some(value) => value
    None =>
      return Err(
        "\{audit_file_var} must name a ledger file inside a directory, got \{debug_quote(raw)}.",
      )
  }
  if is_root_path(parent, platform) {
    return Err(
      "\{audit_file_var}=\{debug_quote(raw)} would mount the filesystem root read-write at \{audit_root_in_container} in the gateway container. Put the ledger in its own directory instead, for example $LIMES_HOME/audit/usage.jsonl (the default) or /var/lib/limes-audit/usage.jsonl.",
    )
  }
  Ok(AuditMount::{
    host_file: raw,
    host_dir: parent,
    container_file: audit_root_in_container + "/" + base,
  })
}

///|
/// The gateway container argv: hardened, in the agent's network namespace, with the
/// shared gateway environment (the key by name only), the audit ledger mounted read-write
/// at /audit (gateway only; the agent never receives it), and the gateway entrypoint.
/// It does not mount the workspace, the state volume or the human channel.
pub fn local_gateway_arguments(
  settings : LauncherSettings,
  name : String,
  agent : String,
  spec : SessionSpec,
  session_id : String,
  label_value : String,
  audit : AuditMount,
  selinux : Bool,
) -> Array[String] {
  let args : Array[String] = ["run", "-d", "--name", name]
  for item in hardening_arguments(settings.profile) {
    args.push(item)
  }
  for item in local_label_arguments(label_value) {
    args.push(item)
  }
  args.push("--network=container:\{agent}")
  args.push("-v")
  args.push(bind_mount(audit.host_dir, audit_root_in_container, false, selinux))
  let env = gateway_environment(settings, spec, EnvValue::Inherited, session_id)
  env.push(Env::{
    name: audit_file_var,
    value: EnvValue::Literal(audit.container_file),
  })
  for item in podman_env_arguments(env) {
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
