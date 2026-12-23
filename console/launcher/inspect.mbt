///|
/// Parsing one local runtime's full JSON `inspect` answer (podman/docker shape:
/// a one-element array, or a bare object). Only the fields the console needs are
/// kept: container ID, ownership labels, process state, configured image and network.

///|
#derive(Eq, Debug)
pub(all) struct InspectInfo {
  id : String?
  labels : Map[String, String]
  running : Bool?
  exit_code : Int32?
  image : String?
  network : String?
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
  Some(InspectInfo::{ id, labels, running, exit_code, image, network, })
}
