///|
/// Parsing one local runtime's full JSON `inspect` answer (podman/docker shape:
/// a one-element array, or a bare object). Only the fields the console needs are
/// kept: container ID, ownership labels, process state, configured image, network,
/// user, environment and bind mounts (the managed toolhost checks its durable state
/// bind, env and user before reusing a running container).

///|
/// One bind mount reported by `inspect` (`Mounts[]`).
#derive(Eq, Debug)
pub(all) struct InspectMount {
  source : String
  destination : String
  rw : Bool
}

///|
#derive(Eq, Debug)
pub(all) struct InspectInfo {
  id : String?
  labels : Map[String, String]
  running : Bool?
  exit_code : Int32?
  image : String?
  network : String?
  user : String?
  env : Map[String, String]
  mounts : Array[InspectMount]
}

///|
fn labels_from_json(value : Json) -> Map[String, String] {
  let labels : Map[String, String] = Map([])
  match value {
    Object(map) =>
      for key, item in map {
        match item {
          String(text) => labels.set(key, text)
          _ => ()
        }
      }
    _ => ()
  }
  labels
}

///|
/// Parse `Config.Env` (`["KEY=VALUE", ...]`) into a map, keeping the first `=` as the
/// separator so values may themselves contain `=`.
fn env_from_json(value : Json) -> Map[String, String] {
  let env : Map[String, String] = Map([])
  match value {
    Array(items) =>
      for item in items {
        match item {
          String(line) =>
            match line.find("=") {
              Some(index) =>
                env.set(line[0:index].to_owned(), line[index + 1:].to_owned())
              None => env.set(line, "")
            }
          _ => ()
        }
      }
    _ => ()
  }
  env
}

///|
/// Parse `Mounts[]` bind entries. Only fields needed to verify a durable bind are kept;
/// entries without a source or destination are skipped.
fn mounts_from_json(value : Json) -> Array[InspectMount] {
  let mounts : Array[InspectMount] = []
  match value {
    Array(items) =>
      for item in items {
        let source = match json_path_string(item, ["Source"]) {
          Some(text) if text.length() > 0 => text
          _ => continue
        }
        let destination = match json_path_string(item, ["Destination"]) {
          Some(text) if text.length() > 0 => text
          _ => continue
        }
        let rw = match json_path(item, ["RW"]) {
          Some(flag) => json_bool(flag).unwrap_or(false)
          None => false
        }
        mounts.push(InspectMount::{ source, destination, rw, })
      }
    _ => ()
  }
  mounts
}

///|
pub fn parse_inspect(raw : String) -> InspectInfo? {
  let parsed = @json.parse(raw) catch { _ => return None }
  let object = match parsed {
    Array(items) => if items.length() == 0 { return None } else { items[0] }
    Object(_) => parsed
    _ => return None
  }
  if !(object is Object(_)) {
    return None
  }
  let id = match json_path_string(object, ["Id"]) {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let labels = match json_path(object, ["Config", "Labels"]) {
    Some(value) => labels_from_json(value)
    None =>
      match json_path(object, ["Labels"]) {
        Some(value) => labels_from_json(value)
        None => Map([])
      }
  }
  let running = match json_path(object, ["State", "Running"]) {
    Some(value) => json_bool(value)
    None => None
  }
  let exit_code = match json_path(object, ["State", "ExitCode"]) {
    Some(value) => json_int32(value)
    None => None
  }
  let image = match json_path_string(object, ["Config", "Image"]) {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let network = match json_path_string(object, ["HostConfig", "NetworkMode"]) {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let user = match json_path_string(object, ["Config", "User"]) {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let env = match json_path(object, ["Config", "Env"]) {
    Some(value) => env_from_json(value)
    None => Map([])
  }
  let mounts = match json_path(object, ["Mounts"]) {
    Some(value) => mounts_from_json(value)
    None => []
  }
  Some(InspectInfo::{
    id,
    labels,
    running,
    exit_code,
    image,
    network,
    user,
    env,
    mounts,
  })
}
