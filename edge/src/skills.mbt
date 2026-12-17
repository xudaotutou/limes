//! Agent Skills discovery and validation for the edge.
//!
//! The edge exposes only the progressive-disclosure index: name, description and location.
//! It never injects a skill body into a task. The model inside the limes session decides
//! whether to open the `SKILL.md` it was told about.

///|
fn skill_root() -> String {
  match @env.get_env_var("LIMES_SKILLS") {
    Some(value) if value.trim().length() > 0 => value
    _ => "/skills"
  }
}

///|
async fn skills_index_json() -> @json.Json {
  let root = skill_root()
  let dir = @skillfs.Dir::at(root)
  let skills = @moonskill.discover(dir) catch { _ => [] }
  let rows : Array[@json.Json] = []
  for skill in skills {
    if @moonskill.validate(skill).length() == 0 {
      rows.push(
        @json.Json::object({
          "name": @json.Json::string(skill.name),
          "description": @json.Json::string(skill.description),
          "location": @json.Json::string(skill.location()),
        }),
      )
    }
  }
  @json.Json::object({
    "root": @json.Json::string(root),
    "skills": @json.Json::array(rows),
  })
}

///|
async fn skill_faults_json(path : String) -> @json.Json {
  let faults = @skillfs.check(path) catch {
    _ => [@moonskill.MissingPath(path)]
  }
  let rows : Array[@json.Json] = []
  for fault in faults {
    rows.push(
      @json.Json::object({
        "kind": @json.Json::string(fault.kind()),
        "message": @json.Json::string(fault.message()),
      }),
    )
  }
  @json.Json::object({
    "path": @json.Json::string(path),
    "faults": @json.Json::array(rows),
  })
}

///|
fn query_parameter(scope : @moonasgi.HttpScope, name : String) -> String? {
  let raw = @utf8.decode_lossy(scope.query_string)
  for pair in raw.split("&") {
    match pair.split_once("=") {
      Some((key, value)) if key == name =>
        return Some(
          @utf8.decode_lossy(@moonasgi.percent_decode(value.to_owned())),
        )
      _ => ()
    }
  }
  None
}

///|
async fn send_json(
  send : @moonasgi.Send,
  status : Int32,
  value : @json.Json,
) -> Unit {
  send(
    @moonasgi.Event::HttpResponseStart(
      status~,
      headers=[
        ("content-type", "application/json; charset=utf-8"),
        ("cache-control", "no-store"),
      ],
      trailers=false,
    ),
  )
  send(
    @moonasgi.Event::HttpResponseBody(
      body=@utf8.encode(value.stringify()),
      more_body=false,
    ),
  )
}

///|
/// A small read-only ASGI app for `/v1/limes/skills` and
/// `/v1/limes/skills/validate?path=...`.
pub fn skills_app() -> @moonasgi.AsgiApp {
  (scope, _receive, send) => {
    match scope {
      @moonasgi.Scope::Http(http) =>
        if http.http_method == "GET" && http.path == "/v1/limes/skills" {
          let value = skills_index_json() catch {
            _ =>
              @json.Json::object({
                "root": @json.Json::string(skill_root()),
                "skills": @json.Json::array([]),
              })
          }
          send_json(send, 200, value)
        } else if http.http_method == "GET" &&
          http.path == "/v1/limes/skills/validate" {
          match query_parameter(http, "path") {
            Some(path) if path.trim().length() > 0 => {
              let value = skill_faults_json(path) catch {
                _ =>
                  @json.Json::object({
                    "path": @json.Json::string(path),
                    "faults": @json.Json::array([]),
                  })
              }
              send_json(send, 200, value)
            }
            _ => {
              let value = @json.Json::object({
                "error": @json.Json::string(
                  "missing required query parameter: path",
                ),
              })
              send_json(send, 400, value)
            }
          }
        } else {
          let value = @json.Json::object({
            "error": @json.Json::string("no such edge endpoint"),
          })
          send_json(send, 404, value)
        }
      _ =>
        send_json(
          send,
          404,
          @json.Json::object({
            "error": @json.Json::string("not an HTTP request"),
          }),
        )
    }
  }
}
