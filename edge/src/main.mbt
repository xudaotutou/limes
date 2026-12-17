//! The optional limes edge.
//!
//! It exposes external protocols (OpenAI/Anthropic, ACP, A2A) while keeping every limes
//! session behind the console's existing operator API. No model loop, tool selection, memory
//! policy or approval lives here.

///|
fn env_or(name : String, fallback : String) -> String {
  match @env.get_env_var(name) {
    Some(value) if value.trim().length() > 0 => value.trim().to_owned()
    _ => fallback
  }
}

///|
fn parse_listen(raw : String) -> Result[(String, Int32), String] {
  match raw.rev_split_once(":") {
    Some((host, port_text)) => {
      let port = @string.parse_int(port_text.to_owned()) catch {
        _ => return Err("LIMES_EDGE_LISTEN has an invalid port: " + raw)
      }
      if port <= 0 || port > 65535 {
        return Err("LIMES_EDGE_LISTEN has an out-of-range port: " + raw)
      }
      Ok((if host.length() == 0 { "127.0.0.1" } else { host.to_owned() }, port))
    }
    None => Err("LIMES_EDGE_LISTEN must be host:port, got: " + raw)
  }
}

///|
fn header_value(headers : Array[(String, String)], name : String) -> String? {
  for header in headers {
    let (key, value) = header
    if key.to_lower() == name {
      return Some(value)
    }
  }
  None
}

///|
fn constant_time_eq(a : String, b : String) -> Bool {
  let left = @utf8.encode(a)
  let right = @utf8.encode(b)
  if left.length() != right.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<left.length() {
    diff = diff | (left[i].to_int() ^ right[i].to_int())
  }
  diff == 0
}

///|
fn authorized(headers : Array[(String, String)], token : String) -> Bool {
  match header_value(headers, "authorization") {
    Some(value) if value.to_lower().has_prefix("bearer ") => {
      let supplied = value[7:].trim().to_owned()
      supplied.length() > 0 && constant_time_eq(supplied, token)
    }
    _ =>
      match header_value(headers, "x-api-key") {
        Some(value) =>
          value.trim().length() > 0 &&
          constant_time_eq(value.trim().to_owned(), token)
        None => false
      }
  }
}

///|
fn http_scope_headers(scope : @moonasgi.Scope) -> Array[(String, String)] {
  match scope {
    @moonasgi.Scope::Http(http) => http.headers
    @moonasgi.Scope::WebSocket(ws) => ws.headers
    @moonasgi.Scope::Lifespan(_) => []
  }
}

///|
fn route_path(scope : @moonasgi.Scope) -> String {
  match scope {
    @moonasgi.Scope::Http(http) => http.path
    @moonasgi.Scope::WebSocket(ws) => ws.path
    @moonasgi.Scope::Lifespan(_) => ""
  }
}

///|
async fn health(send : @moonasgi.Send) -> Unit {
  send_json(
    send,
    200,
    @json.Json::object({
      "ok": @json.Json::boolean(true),
      "service": @json.Json::string("limes-edge"),
    }),
  )
}

///|
async fn not_found(send : @moonasgi.Send, message : String) -> Unit {
  send_json(
    send,
    404,
    @json.Json::object({ "error": @json.Json::string(message) }),
  )
}

///|
fn edge_app(
  token : String,
  openai_app : @moonasgi.AsgiApp,
  acp_app : @moonasgi.AsgiApp,
  a2a_app : @moonasgi.AsgiApp,
) -> @moonasgi.AsgiApp {
  (scope, receive, send) => {
    let path = route_path(scope)
    if path == "/health" {
      health(send)
      return
    }
    if !authorized(http_scope_headers(scope), token) {
      send_json(
        send,
        401,
        @json.Json::object({
          "error": @json.Json::string("missing or invalid bearer token"),
        }),
      )
      return
    }
    match scope {
      @moonasgi.Scope::Http(http) =>
        if http.http_method == "GET" &&
          (
            http.path == "/v1/limes/skills" ||
            http.path == "/v1/limes/skills/validate"
          ) {
          // The skills app is a small router of its own; invoke it through a fresh scope.
          let skills = skills_app()
          skills(@moonasgi.Scope::Http(http), receive, send)
        } else if http.path.has_prefix("/v1/") {
          openai_app(@moonasgi.Scope::Http(http), receive, send)
        } else if http.path == "/acp" {
          acp_app(@moonasgi.Scope::Http(http), receive, send)
        } else if http.path == "/a2a" ||
          http.path == "/.well-known/agent-card.json" {
          a2a_app(@moonasgi.Scope::Http(http), receive, send)
        } else {
          not_found(send, "no such edge endpoint")
        }
      @moonasgi.Scope::WebSocket(ws) =>
        if ws.path == "/acp" {
          acp_app(@moonasgi.Scope::WebSocket(ws), receive, send)
        } else {
          not_found(send, "no such edge websocket endpoint")
        }
      @moonasgi.Scope::Lifespan(_) => ()
    }
  }
}

///|
async fn main {
  let token = env_or("LIMES_EDGE_TOKEN", "")
  if token.length() == 0 {
    eprintln(
      "limes-edge: LIMES_EDGE_TOKEN is required (single-operator bearer token)",
    )
    @env.exit(2)
  }
  let listen = env_or("LIMES_EDGE_LISTEN", "127.0.0.1:19080")
  let (host, port) = match parse_listen(listen) {
    Ok(value) => value
    Err(message) => {
      eprintln("limes-edge: " + message)
      @env.exit(2)
    }
  }
  let console_url = env_or("LIMES_CONSOLE_URL", "http://127.0.0.1:18991")
  let public_url = env_or("LIMES_EDGE_PUBLIC_URL", "http://" + listen)
  let model = env_or("LIMES_EDGE_MODEL", "")
  let runner = TaskRunner::new(console_url~, bearer=token, model~)
  let provider : &@moonmuse.Provider = LimesProvider::new(runner)
  let openai_app = @serve.serve(
    provider,
    dialects=[@openai.dialect, @anthropic.dialect],
    keys=@serve.StaticKeys::new([token]),
  )
  let acp_agent = LimesAcpAgent::new(runner)
  let acp_app = @acp_asgi.to_asgi(acp_agent, path="/acp")
  let a2a_app = @a2a_asgi.to_asgi(a2a_server(runner, public_url), options={
    rpc_path: "/a2a",
    card_path: "/.well-known/agent-card.json",
    cache_seconds: 0,
    rest_path: None,
  })
  let app = edge_app(token, openai_app, acp_app, a2a_app)
  @mooncat.serve(app, host~, port~)
}
