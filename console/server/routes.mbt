///|
/// Exact-path route matching for the console HTTP surface.
///
/// MoonBack's own router normalizes repeated and trailing slashes, while axum/matchit
/// (the Rust oracle) matches paths exactly. The adapter therefore matches `req.path`
/// itself, in raw (still percent-encoded) form, and only percent-decodes route parameters
/// afterwards. The rules mirror axum 0.8:
///
/// - `/api/health`, `/api/sessions`, `/api/sessions/{id}`, `/api/tools`, and the three
///   `/sessions/{id}/{events,messages,stop}` routes match exactly;
/// - everything else is the catch-all route `/{*path}`, which is GET/HEAD only;
/// - a session id segment may be empty only on the suffixed routes
///   (`/api/sessions//events` matches with id `""`), matching matchit's behaviour for
///   the Rust oracle.
priv enum RouteKind {
  Health
  Sessions
  SessionDetail
  SessionEvents
  SessionMessages
  SessionStop
  Retention
  RetentionPrune
  Tools
  Echo
  Static
}

///|
priv struct RouteMatch {
  kind : RouteKind
  /// Raw (percent-encoded) id parameter for a session-scoped route; empty otherwise.
  raw_id : String
  /// Raw path captured by the catch-all, without the one leading slash.
  raw_tail : String
  /// The axum `Allow` header value for this route.
  allow : String
}

///|
fn static_route(tail : String) -> RouteMatch {
  { kind: Static, raw_id: "", raw_tail: tail, allow: "GET,HEAD", }
}

///|
fn match_route(raw_path : String) -> RouteMatch {
  if raw_path == "/api/health" {
    return { kind: Health, raw_id: "", raw_tail: "", allow: "GET,HEAD", }
  }
  if raw_path == "/api/sessions" {
    return { kind: Sessions, raw_id: "", raw_tail: "", allow: "GET,HEAD,POST", }
  }
  if raw_path == "/api/retention" {
    return { kind: Retention, raw_id: "", raw_tail: "", allow: "GET,HEAD", }
  }
  if raw_path == "/api/retention/prune" {
    return { kind: RetentionPrune, raw_id: "", raw_tail: "", allow: "POST", }
  }
  if raw_path == "/api/tools" {
    return { kind: Tools, raw_id: "", raw_tail: "", allow: "GET,HEAD", }
  }
  if raw_path.has_prefix("/api/sessions/") {
    let rest = raw_path[14:].to_owned()
    match rest.find("/") {
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        if suffix == "/events" {
          return {
            kind: SessionEvents,
            raw_id,
            raw_tail: "",
            allow: "GET,HEAD",
          }
        }
        if suffix == "/messages" {
          return { kind: SessionMessages, raw_id, raw_tail: "", allow: "POST", }
        }
        if suffix == "/stop" {
          return { kind: SessionStop, raw_id, raw_tail: "", allow: "POST", }
        }
      }
      None =>
        if rest.length() > 0 {
          return {
            kind: SessionDetail,
            raw_id: rest,
            raw_tail: "",
            allow: "GET,HEAD,DELETE",
          }
        }
    }
  }
  let tail = if raw_path.has_prefix("/") {
    raw_path[1:].to_owned()
  } else {
    raw_path
  }
  static_route(tail)
}

///|
fn route_allows(route : RouteMatch, meth : @http.RequestMethod) -> Bool {
  match meth {
    Get => route.allow.contains("GET")
    Head => route.allow.contains("HEAD")
    Post => route.allow.contains("POST")
    Delete => route.allow.contains("DELETE")
    _ => false
  }
}
