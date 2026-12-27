///|
/// Exact-path route matching for the console HTTP surface.
///
/// MoonBack's own router normalizes repeated and trailing slashes, while axum/matchit
/// (the Rust oracle) matches paths exactly. The adapter therefore matches `req.path`
/// itself, in raw (still percent-encoded) form, and only percent-decodes route parameters
/// afterwards. The rules mirror axum 0.8:
///
/// - `/api/health`, `/api/audit`, `/api/outbox` (GET,HEAD), `/api/outbox/reconcile`
///   (POST only), `/api/sessions`, `/api/sessions/{id}`, `/api/tools`,
///   `/api/host`, `/api/projects`, `/api/projects/{id}`, `/api/tool-proposals` and its
///   `{id}[/grant|/reject|/revoke]` routes, `/api/uploads`, the registry routes
///   (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`
///   and their `{name}`/`{id}`/`import`/`default`/`start|stop|restart` suffixes), the
///   `/sessions/{id}/{events,journal,messages,stop,provider}` routes and the session file/P1b routes
///   (`sources`, `workspace`, `diff`, `artifacts`, `human-files`, `export/patch`, `push`)
///   match exactly; `GET /api/sessions/{id}/journal` is the read-only durable-facts view
///   (GET only: other methods get 405 with `Allow: GET`);
/// - everything else is the catch-all route `/{*path}`, which is GET/HEAD only;
/// - a session id segment may be empty only on the suffixed routes
///   (`/api/sessions//events` matches with id `""`), matching matchit's behaviour for
///   the Rust oracle.
priv enum RouteKind {
  Health
  Audit
  Sessions
  SessionDetail
  SessionEvents
  SessionJournal
  SessionMessages
  SessionStop
  SessionSources
  SessionSourceContent
  SessionWorkspace
  SessionWorkspaceFile
  SessionDiff
  SessionArtifacts
  SessionArtifactDetail
  SessionArtifactPreview
  SessionHumanFiles
  SessionProvider
  SessionExportPatch
  SessionPush
  Projects
  ProjectDetail
  ToolProposals
  ToolProposalDetail
  ToolProposalGrant
  ToolProposalReject
  ToolProposalRevoke
  Uploads
  UploadContent
  UploadDetail
  Host
  Retention
  RetentionPrune
  Outbox
  OutboxReconcile
  Tools
  Providers
  ProviderDetail
  ProviderDefault
  McpServers
  McpServerDetail
  McpServerDiscover
  Secrets
  SecretDetail
  Skills
  SkillImport
  SkillDetail
  Toolhost
  ToolhostStart
  ToolhostStop
  ToolhostRestart
  Echo
  Static
}

///|
priv struct RouteMatch {
  kind : RouteKind
  /// Raw (percent-encoded) id parameter for a session-scoped route; empty otherwise.
  raw_id : String
  /// Raw source id for `GET /api/sessions/{id}/sources/{sid}/content`.
  raw_sid : String
  /// Raw artifact id for `GET /api/sessions/{id}/artifacts/{aid}[/preview]`.
  raw_aid : String
  /// Raw path captured by the catch-all, without the one leading slash.
  raw_tail : String
  /// The axum `Allow` header value for this route.
  allow : String
}

///|
fn route_match(kind : RouteKind, allow : String) -> RouteMatch {
  { kind, raw_id: "", raw_sid: "", raw_aid: "", raw_tail: "", allow, }
}

///|
fn static_route(tail : String) -> RouteMatch {
  {
    kind: Static,
    raw_id: "",
    raw_sid: "",
    raw_aid: "",
    raw_tail: tail,
    allow: "GET,HEAD",
  }
}

///|
fn match_session_route(raw_id : String, suffix : String) -> RouteMatch? {
  if suffix == "/events" {
    return Some({
      kind: SessionEvents,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  // The durable journal/checkpoint read model (ADR 0037) is read-only: GET only, so a
  // write verb (and HEAD) answers 405 with `Allow: GET`.
  if suffix == "/journal" {
    return Some({
      kind: SessionJournal,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET",
    })
  }
  if suffix == "/messages" {
    return Some({
      kind: SessionMessages,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "POST",
    })
  }
  if suffix == "/stop" {
    return Some({
      kind: SessionStop,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "POST",
    })
  }
  if suffix == "/sources" {
    return Some({
      kind: SessionSources,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  if suffix == "/workspace" {
    return Some({
      kind: SessionWorkspace,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  if suffix == "/workspace/file" {
    return Some({
      kind: SessionWorkspaceFile,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  if suffix == "/diff" {
    return Some({
      kind: SessionDiff,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  if suffix == "/artifacts" {
    return Some({
      kind: SessionArtifacts,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD,POST",
    })
  }
  if suffix == "/human-files" {
    return Some({
      kind: SessionHumanFiles,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,POST",
    })
  }
  if suffix == "/export/patch" {
    return Some({
      kind: SessionExportPatch,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,HEAD",
    })
  }
  if suffix == "/push" {
    return Some({
      kind: SessionPush,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "POST",
    })
  }
  if suffix == "/provider" {
    return Some({
      kind: SessionProvider,
      raw_id,
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "GET,PUT",
    })
  }
  // /sources/{sid}/content — the id is one segment, still percent-encoded here.
  if suffix.has_prefix("/sources/") && suffix.has_suffix("/content") {
    let start = 9
    let end = suffix.length() - 8
    if end > start {
      let raw_sid = suffix[start:end].to_owned()
      if !raw_sid.contains("/") {
        return Some({
          kind: SessionSourceContent,
          raw_id,
          raw_sid,
          raw_aid: "",
          raw_tail: "",
          allow: "GET,HEAD",
        })
      }
    }
  }
  // /artifacts/{aid} and /artifacts/{aid}/preview — one segment each.
  if suffix.has_prefix("/artifacts/") {
    let rest = suffix[11:].to_owned()
    if rest.has_suffix("/preview") {
      let aid = rest[:rest.length() - 8].to_owned()
      if aid.length() > 0 && !aid.contains("/") {
        return Some({
          kind: SessionArtifactPreview,
          raw_id,
          raw_sid: "",
          raw_aid: aid,
          raw_tail: "",
          allow: "GET,HEAD",
        })
      }
    } else if rest.length() > 0 && !rest.contains("/") {
      return Some({
        kind: SessionArtifactDetail,
        raw_id,
        raw_sid: "",
        raw_aid: rest,
        raw_tail: "",
        allow: "GET,HEAD",
      })
    }
  }
  None
}

///|
fn match_route(raw_path : String) -> RouteMatch {
  if raw_path == "/api/health" {
    return route_match(Health, "GET,HEAD")
  }
  if raw_path == "/api/audit" {
    return route_match(Audit, "GET,HEAD")
  }
  if raw_path == "/api/sessions" {
    return route_match(Sessions, "GET,HEAD,POST")
  }
  if raw_path == "/api/uploads" {
    return route_match(Uploads, "POST")
  }
  if raw_path == "/api/host" {
    return route_match(Host, "GET,HEAD")
  }
  if raw_path == "/api/retention" {
    return route_match(Retention, "GET,HEAD")
  }
  if raw_path == "/api/retention/prune" {
    return route_match(RetentionPrune, "POST")
  }
  if raw_path == "/api/outbox" {
    return route_match(Outbox, "GET,HEAD")
  }
  if raw_path == "/api/outbox/reconcile" {
    return route_match(OutboxReconcile, "POST")
  }
  if raw_path == "/api/tools" {
    return route_match(Tools, "GET,HEAD")
  }
  if raw_path.has_prefix("/api/uploads/") {
    let rest = raw_path[13:].to_owned()
    match rest.find("/") {
      None =>
        if rest.length() > 0 {
          // DELETE /api/uploads/{id} — only the staging directory, never bytes.
          return {
            kind: UploadDetail,
            raw_id: rest,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "DELETE",
          }
        }
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        if raw_id.length() > 0 && suffix == "/content" {
          return {
            kind: UploadContent,
            raw_id,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "PUT",
          }
        }
      }
    }
  }
  if raw_path == "/api/tool-proposals" {
    return route_match(ToolProposals, "GET,HEAD")
  }
  if raw_path.has_prefix("/api/tool-proposals/") {
    let rest = raw_path[20:].to_owned()
    match rest.find("/") {
      None =>
        if rest.length() > 0 {
          return {
            kind: ToolProposalDetail,
            raw_id: rest,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "GET,HEAD",
          }
        }
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        if raw_id.length() > 0 {
          if suffix == "/grant" {
            return {
              kind: ToolProposalGrant,
              raw_id,
              raw_sid: "",
              raw_aid: "",
              raw_tail: "",
              allow: "POST",
            }
          }
          if suffix == "/reject" {
            return {
              kind: ToolProposalReject,
              raw_id,
              raw_sid: "",
              raw_aid: "",
              raw_tail: "",
              allow: "POST",
            }
          }
          if suffix == "/revoke" {
            return {
              kind: ToolProposalRevoke,
              raw_id,
              raw_sid: "",
              raw_aid: "",
              raw_tail: "",
              allow: "POST",
            }
          }
        }
      }
    }
  }
  if raw_path == "/api/projects" {
    return route_match(Projects, "GET,POST")
  }
  if raw_path.has_prefix("/api/projects/") {
    let rest = raw_path[14:].to_owned()
    if rest.length() > 0 && !rest.contains("/") {
      return {
        kind: ProjectDetail,
        raw_id: rest,
        raw_sid: "",
        raw_aid: "",
        raw_tail: "",
        allow: "GET,PUT,DELETE",
      }
    }
  }
  if raw_path == "/api/providers" {
    return route_match(Providers, "GET,HEAD,POST")
  }
  if raw_path.has_prefix("/api/providers/") {
    let rest = raw_path[15:].to_owned()
    match rest.find("/") {
      None =>
        if rest.length() > 0 {
          return {
            kind: ProviderDetail,
            raw_id: rest,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "PUT,DELETE",
          }
        }
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        if raw_id.length() > 0 && suffix == "/default" {
          return {
            kind: ProviderDefault,
            raw_id,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "POST",
          }
        }
      }
    }
  }
  if raw_path == "/api/mcp-servers" {
    return route_match(McpServers, "GET,HEAD,POST")
  }
  if raw_path.has_prefix("/api/mcp-servers/") {
    let rest = raw_path[17:].to_owned()
    match rest.find("/") {
      None =>
        if rest.length() > 0 {
          return {
            kind: McpServerDetail,
            raw_id: rest,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "PUT,DELETE",
          }
        }
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        if raw_id.length() > 0 && suffix == "/discover" {
          return {
            kind: McpServerDiscover,
            raw_id,
            raw_sid: "",
            raw_aid: "",
            raw_tail: "",
            allow: "POST",
          }
        }
      }
    }
  }
  if raw_path == "/api/secrets" {
    return route_match(Secrets, "GET,HEAD,POST")
  }
  if raw_path.has_prefix("/api/secrets/") {
    let rest = raw_path[13:].to_owned()
    if rest.length() > 0 && !rest.contains("/") {
      return {
        kind: SecretDetail,
        raw_id: rest,
        raw_sid: "",
        raw_aid: "",
        raw_tail: "",
        allow: "DELETE",
      }
    }
  }
  if raw_path == "/api/skills" {
    return route_match(Skills, "GET,HEAD")
  }
  if raw_path == "/api/skills/import" {
    // POST is the import endpoint; PUT/DELETE address a skill named literally "import"
    // through the normal detail handler, so that valid name is not shadowed by the route.
    return {
      kind: SkillImport,
      raw_id: "import",
      raw_sid: "",
      raw_aid: "",
      raw_tail: "",
      allow: "POST,DELETE,PUT",
    }
  }
  if raw_path.has_prefix("/api/skills/") {
    let rest = raw_path[12:].to_owned()
    if rest.length() > 0 && !rest.contains("/") {
      return {
        kind: SkillDetail,
        raw_id: rest,
        raw_sid: "",
        raw_aid: "",
        raw_tail: "",
        allow: "DELETE,PUT",
      }
    }
  }
  if raw_path == "/api/toolhost" {
    return route_match(Toolhost, "GET,HEAD")
  }
  if raw_path == "/api/toolhost/start" {
    return route_match(ToolhostStart, "POST")
  }
  if raw_path == "/api/toolhost/stop" {
    return route_match(ToolhostStop, "POST")
  }
  if raw_path == "/api/toolhost/restart" {
    return route_match(ToolhostRestart, "POST")
  }
  if raw_path.has_prefix("/api/sessions/") {
    let rest = raw_path[14:].to_owned()
    match rest.find("/") {
      Some(index) => {
        let raw_id = rest[:index].to_owned()
        let suffix = rest[index:].to_owned()
        match match_session_route(raw_id, suffix) {
          Some(route) => return route
          None => ()
        }
      }
      None =>
        if rest.length() > 0 {
          return {
            kind: SessionDetail,
            raw_id: rest,
            raw_sid: "",
            raw_aid: "",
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
    Put => route.allow.contains("PUT")
    Delete => route.allow.contains("DELETE")
    _ => false
  }
}
