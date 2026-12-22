///|
/// config.json for the local-first CLI: the settings `setup` writes and `start` reads.
///
/// The file deliberately holds no secrets. The console secret store lives beside it in
/// `<config>/secrets` (0700, files 0600), and the console token is generated for each
/// `start` and never saved. `version` is the schema version (1); `console_image` and
/// `socket` were added without bumping it, so an older file without them still loads
/// (`console_image` defaults to `limes-console:dev`, `socket` is derived at `start`).

///|
pub const CONFIG_VERSION : Int32 = 1

///|
/// The stored configuration. `image` is the session container image, `console_image`
/// the console container image, `ui_dist` an absolute path (the image's `/ui` when the
/// host has no built UI), `listen` a canonical socket address, `runtime` one of kiri,
/// docker or podman, and `socket` the resolved runtime socket (absent in older files).
#derive(Eq, Debug)
pub(all) struct ConsoleConfig {
  runtime : @launcher.RuntimeProfile
  command : String
  image : String
  console_image : String
  ui_dist : String
  listen : String
  socket : String?
}

///|
pub fn ConsoleConfig::to_json(self : ConsoleConfig) -> @json.Json {
  @json.Json::object({
    "version": @json.Json::number(1.0, repr="1"),
    "runtime": @json.Json::string(self.runtime.as_str()),
    "command": @json.Json::string(self.command),
    "image": @json.Json::string(self.image),
    "console_image": @json.Json::string(self.console_image),
    "ui_dist": @json.Json::string(self.ui_dist),
    "listen": @json.Json::string(self.listen),
    "socket": match self.socket {
      Some(path) => @json.Json::string(path)
      None => @json.Json::null()
    },
  })
}

///|
/// Pretty-printed JSON with a trailing newline. Never includes a token or a key.
pub fn ConsoleConfig::to_json_string(self : ConsoleConfig) -> String {
  self.to_json().stringify(indent=2) + "\n"
}

///|
fn config_missing_field(name : String) -> String {
  "config.json is missing the \"\{name}\" field; run `limes-console setup` to rewrite it"
}

///|
fn config_string_field(
  map : Map[String, @json.Json],
  name : String,
) -> Result[String, String] {
  match map.get(name) {
    Some(@json.Json::String(text)) => {
      let value = text.trim().to_owned()
      if value.length() == 0 {
        Err("config.json field \"\{name}\" must not be empty")
      } else {
        Ok(value)
      }
    }
    Some(_) => Err("config.json field \"\{name}\" must be a string")
    None => Err(config_missing_field(name))
  }
}

///|
/// Parse one config.json value. Field errors name the field and what is wrong; the
/// caller adds the file path.
pub fn ConsoleConfig::from_json(
  value : @json.Json,
  platform : String,
) -> Result[ConsoleConfig, String] {
  let map = match value {
    @json.Json::Object(map) => map
    _ => return Err("config.json must be a JSON object")
  }
  match map.get("version") {
    Some(@json.Json::Number(number, ..)) =>
      if number != 1.0 {
        return Err(
          "config.json has version \{number.to_string()}; this limes-console understands version \{CONFIG_VERSION}. Run `limes-console setup` to rewrite it.",
        )
      }
    Some(_) => return Err("config.json field \"version\" must be the number 1")
    None => return Err(config_missing_field("version"))
  }
  let runtime_text = match config_string_field(map, "runtime") {
    Ok(text) => text
    Err(error) => return Err(error)
  }
  let runtime = match @launcher.RuntimeProfile::from_name(runtime_text) {
    Some(profile) => profile
    None =>
      return Err(
        "config.json field \"runtime\" must be kiri, docker or podman, got \{@core.debug_quote(runtime_text)}",
      )
  }
  let command = match config_string_field(map, "command") {
    Ok(text) => text
    Err(error) => return Err(error)
  }
  let image = match config_string_field(map, "image") {
    Ok(text) => text
    Err(error) => return Err(error)
  }
  let console_image = match map.get("console_image") {
    None => default_console_image
    Some(_) =>
      match config_string_field(map, "console_image") {
        Ok(text) => text
        Err(error) => return Err(error)
      }
  }
  let ui_dist = match config_string_field(map, "ui_dist") {
    Ok(text) => text
    Err(error) => return Err(error)
  }
  if !is_absolute_path(ui_dist, platform) {
    return Err(
      "config.json field \"ui_dist\" must be an absolute path, got \{@core.debug_quote(ui_dist)}; run `limes-console setup` to rewrite it",
    )
  }
  let listen_raw = match config_string_field(map, "listen") {
    Ok(text) => text
    Err(error) => return Err(error)
  }
  let listen = match @core.ListenAddr::parse(listen_raw) {
    Ok(parsed) => parsed.to_string()
    Err(_) =>
      return Err(
        "config.json field \"listen\" is not a socket address: \{@core.debug_quote(listen_raw)} (expected IP:port, e.g. 127.0.0.1:18991)",
      )
  }
  let socket = match map.get("socket") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(text)) => {
      let value = text.trim().to_owned()
      if value.length() == 0 {
        return Err(
          "config.json field \"socket\" must not be empty when present; run `limes-console setup` to rewrite it",
        )
      }
      Some(value)
    }
    Some(_) =>
      return Err("config.json field \"socket\" must be a string or null")
  }
  Ok(ConsoleConfig::{
    runtime,
    command,
    image,
    console_image,
    ui_dist,
    listen,
    socket,
  })
}

///|
/// Parse config.json text; parse errors are reported without a path (the loader adds it).
pub fn parse_config_json(
  text : String,
  platform : String,
) -> Result[ConsoleConfig, String] {
  let value = @json.parse(text, preserve_number_repr=true) catch {
    error => return Err("config.json is not valid JSON: \{error.to_string()}")
  }
  ConsoleConfig::from_json(value, platform)
}

///|
/// Read and validate config.json. A missing file tells the caller to run setup; other
/// failures carry the path and the specific problem.
pub async fn load_config_file(
  path : String,
  platform : String,
) -> Result[ConsoleConfig, String] {
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return Err(
      "no config.json at \{@core.debug_quote(path)}; run `limes-console setup` first",
    )
  }
  let text = @fs.read_text(path) catch {
    error =>
      return Err(
        "could not read \{@core.debug_quote(path)}: \{error.to_string()}",
      )
  }
  match parse_config_json(text, platform) {
    Ok(config) => Ok(config)
    Err(error) => Err("cannot use \{@core.debug_quote(path)}: \{error}")
  }
}

///|
async fn remove_if_exists(path : String) -> Unit {
  @fs.remove(path, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// Write a secret file atomically with mode 0600: the content goes to a sibling temp
/// file created 0600, is chmodded to 0600, and is then renamed over the destination.
async fn write_private_file(
  path : String,
  content : String,
) -> Result[Unit, String] {
  let temp = path + ".tmp"
  @fs.write_text(temp, content, create_mode=CreateOrTruncate, permission=0o600) catch {
    error =>
      return Err(
        "could not write \{@core.debug_quote(path)}: \{error.to_string()}",
      )
  }
  let mut chmod_failed : String? = None
  @fs.chmod(temp, 0o600) catch {
    error => chmod_failed = Some(error.to_string())
  }
  match chmod_failed {
    Some(detail) =>
      if @launcher.host_platform() != "windows" {
        remove_if_exists(temp)
        return Err(
          "could not set permissions 0600 on \{@core.debug_quote(path)}: \{detail}",
        )
      }
    None => ()
  }
  let mut rename_failed : String? = None
  @fs.rename(temp, path, replace=true) catch {
    error => rename_failed = Some(error.to_string())
  }
  match rename_failed {
    Some(detail) => {
      remove_if_exists(temp)
      Err("could not replace \{@core.debug_quote(path)}: \{detail}")
    }
    None => Ok(())
  }
}

///|
/// Create the config directory with mode 0700 if it does not exist. An existing
/// directory is accepted as-is (its mode is not tightened); an existing non-directory
/// is a clear error.
pub async fn ensure_config_dir(dir : String) -> Result[Unit, String] {
  let exists = @fs.exists(dir) catch { _ => false }
  if exists {
    let is_dir = try (@fs.kind(dir) is Directory) catch {
      _ => false
    }
    if is_dir {
      return Ok(())
    }
    return Err(
      "config directory \{@core.debug_quote(dir)} exists but is not a directory",
    )
  }
  @fs.mkdir(dir, permission=0o700, recursive=true, allow_existing=true) catch {
    error =>
      return Err(
        "could not create config directory \{@core.debug_quote(dir)}: \{error.to_string()}",
      )
  }
  // Undo a restrictive umask so the directory is actually 0700.
  @fs.chmod(dir, 0o700) catch {
    _ => ()
  }
  Ok(())
}

///|
/// Write config.json atomically with mode 0600.
pub async fn save_config_file(
  path : String,
  config : ConsoleConfig,
) -> Result[Unit, String] {
  write_private_file(path, config.to_json_string())
}

///|
/// Create the console secret store directory (`<config>/secrets`, 0700) if missing and
/// enforce 0700 on it. An existing symlink or non-directory there is a clear error. The
/// console container mounts this directory read-write at `/config/secrets`; no agent
/// container ever mounts it.
pub async fn ensure_secrets_dir(dir : String) -> Result[Unit, String] {
  let kind = @fs.kind(dir, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  match kind {
    Directory => ()
    SymLink =>
      return Err(
        "the console secret directory \{@core.debug_quote(dir)} is a symlink, not a directory; remove it and rerun setup/start",
      )
    Unknown =>
      @fs.mkdir(dir, permission=0o700, recursive=true, allow_existing=true) catch {
        error =>
          return Err(
            "could not create the console secret directory \{@core.debug_quote(dir)}: \{error.to_string()}",
          )
      }
    _ =>
      return Err(
        "the console secret directory \{@core.debug_quote(dir)} exists but is not a directory; remove it and rerun setup/start",
      )
  }
  @fs.chmod(dir, 0o700) catch {
    error =>
      return Err(
        "could not set mode 0700 on the console secret directory \{@core.debug_quote(dir)}: \{error.to_string()}",
      )
  }
  Ok(())
}
