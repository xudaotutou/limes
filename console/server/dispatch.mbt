///|
/// The console's MoonBack adapter: one app-level middleware owns authentication, exact-path
/// routing and the 404/405 rules, then dispatches to the API handlers or the static server.
///
/// Authentication runs on the raw request path before percent-decoding, exactly as axum's
/// middleware does: `/api/health` and every path outside `/api/` are public; `/api/...`
/// paths require an identity even when they do not exist, so 401 never leaks 404. A request
/// whose method is not allowed for its route still authenticates first, and its 401 carries
/// the route's `Allow` header (axum's MethodRouter adds it to the fallback response).

///|
priv struct ServerState {
  config : @core.Config
  launcher : @launcher.Launcher
  /// The effective MCP control (DB MCP servers + DB active tools + control server) that
  /// `GET /api/tools`, the internal MCP lease/policy endpoints, catalogs and session
  /// creation use. Rebuilt from `console.db` and the toolhost state on every MCP-touching
  /// request (the database is the source; there is no registry file to watch).
  mut mcp : @core.McpControl
  /// Signature of the effective control the catalogs were last written from; a changed
  /// signature rewrites the global and per-session catalogs.
  mut mcp_signature : String?
  /// The provider control plane built from `console.db`; refreshed at startup, after
  /// provider/session-provider mutations and on every lease so changes take effect at once.
  mut provider : @core.ProviderControl
  /// The Phase 0 shim keeps POST /api/echo for its smoke test; the production app does not
  /// expose it.
  legacy_echo : Bool
}

///|
fn echo_route() -> RouteMatch {
  {
    kind: Echo,
    raw_id: "",
    raw_sid: "",
    raw_aid: "",
    raw_tail: "",
    allow: "POST",
  }
}

///|
async fn echo_handler(
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  match read_body_limited(req, max_body_bytes) {
    Ok(bytes) =>
      send_json_value(
        req,
        res,
        200,
        Json::object({ "bytes": json_int(bytes.length()) }),
      )
    Err(BodyTooLarge) =>
      send_error_json(
        req,
        res,
        413,
        "request body must be at most " + max_body_bytes.to_string() + " bytes",
      )
    Err(BodyReadFailed) =>
      send_error_json(req, res, 400, "could not read request body")
  }
}

///|
async fn health_handler(
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  send_json_value(req, res, 200, Json::object({ "ok": Json::boolean(true) }))
}

///|
fn route_allow_headers(route : RouteMatch) -> Map[String, String] {
  { "Allow": route.allow }
}

///|
async fn dispatch(
  state : ServerState,
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let raw_path = req.path.to_owned()
  // The model-facing control MCP endpoint (ADR 0033): internal service-token auth plus
  // `x-limes-session-id`, never the operator bearer token and never the static shell.
  if raw_path == "/mcp" {
    handle_control_mcp(state, req, res)
    return
  }
  // The gateway's MCP lease API has its own service-token authentication and is never
  // part of the operator API or the public static shell.
  if raw_path.has_prefix("/internal/") {
    handle_internal_control(state, req, res)
    return
  }
  let route = if state.legacy_echo && raw_path == "/api/echo" {
    echo_route()
  } else {
    match_route(raw_path)
  }
  let allowed = route_allows(route, req.meth)

  // Auth: every /api/ path except the health probe needs an identity, including unknown
  // routes and wrong-method requests. The core authenticates the shared bearer token.
  let identity : @core.Identity? = match
    @core.authenticate_request(state.config.auth, raw_path, fn(name) {
      req.headers.get(name).map(value => value.to_owned())
    }) {
    Ok(identity) => identity
    Err(failure) => {
      let headers : Map[String, String] = Map([])
      if failure.challenge {
        headers["WWW-Authenticate"] = "Bearer"
      }
      if !allowed {
        headers["Allow"] = route.allow
      }
      send_error_json(req, res, 401, failure.message, extra=headers)
      return
    }
  }

  if !allowed {
    send_empty(req, res, 405, extra=route_allow_headers(route))
    return
  }

  // The registry surface (ADR 0035) writes its own responses (JSON or 204) because it
  // returns 201/204 and awaits launcher calls; auth and the 405/Allow rule already ran.
  if route_is_registry(route.kind) {
    let who = match identity {
      Some(identity) => identity
      None => {
        send_error_json(req, res, 401, "missing or invalid bearer token", extra={
          "WWW-Authenticate": "Bearer",
        })
        return
      }
    }
    let decoded_id = match decode_path_param(route.raw_id, "id") {
      Ok(value) => value
      Err(message) => {
        send_text_value(req, res, 400, message)
        return
      }
    }
    let outcome = handle_registry_route(
      state,
      req,
      res,
      who,
      route.kind,
      decoded_id,
    )
    match outcome {
      Ok(_) => ()
      Err(error) => send_api_error(req, res, error)
    }
    return
  }

  // The session file surface writes its own responses (JSON, raw bytes, text, 204) so
  // streamed downloads/uploads and HEAD never buffer a reply object. Auth and the
  // 405/Allow rule above already ran; the path parameters are decoded here, once.
  let is_file_route = match route.kind {
    Uploads
    | UploadContent
    | UploadDetail
    | Host
    | SessionSources
    | SessionSourceContent
    | SessionWorkspace
    | SessionWorkspaceFile
    | SessionDiff
    | SessionArtifacts
    | SessionArtifactDetail
    | SessionArtifactPreview
    | SessionHumanFiles
    | SessionExportPatch
    | SessionPush
    | Projects
    | ProjectDetail => true
    _ => false
  }
  if is_file_route {
    let who = match identity {
      Some(identity) => identity
      None => {
        send_error_json(req, res, 401, "missing or invalid bearer token", extra={
          "WWW-Authenticate": "Bearer",
        })
        return
      }
    }
    let decoded_id = match decode_path_param(route.raw_id, "id") {
      Ok(value) => value
      Err(message) => {
        send_text_value(req, res, 400, message)
        return
      }
    }
    let decoded_sid = match decode_path_param(route.raw_sid, "sid") {
      Ok(value) => value
      Err(message) => {
        send_text_value(req, res, 400, message)
        return
      }
    }
    let decoded_aid = match decode_path_param(route.raw_aid, "aid") {
      Ok(value) => value
      Err(message) => {
        send_text_value(req, res, 400, message)
        return
      }
    }
    let outcome = handle_file_route(
      state,
      req,
      res,
      who,
      route.kind,
      decoded_id,
      decoded_sid,
      decoded_aid,
    )
    match outcome {
      Ok(_) => ()
      Err(error) => send_api_error(req, res, error)
    }
    return
  }

  match route.kind {
    Health => health_handler(req, res)
    Echo => echo_handler(req, res)
    Static => serve_static(req, res, state.config.ui_dist, route.raw_tail)
    _ => {
      let who = match identity {
        Some(identity) => identity
        None => {
          send_error_json(req, res, 401, "missing or invalid bearer token", extra={
            "WWW-Authenticate": "Bearer",
          })
          return
        }
      }
      let decoded_id = match route.kind {
        SessionDetail
        | SessionEvents
        | SessionJournal
        | SessionMessages
        | SessionStop
        | ToolProposalDetail
        | ToolProposalGrant
        | ToolProposalReject
        | ToolProposalRevoke =>
          match decode_path_param(route.raw_id, "id") {
            Ok(id) => id
            Err(message) => {
              send_text_value(req, res, 400, message)
              return
            }
          }
        _ => ""
      }
      let outcome : Result[ApiReply, ApiError] = match route.kind {
        Audit => handle_audit(state, req)
        Outbox => handle_outbox(state, req)
        OutboxReconcile => handle_outbox_reconcile(state, req)
        Sessions =>
          if req.meth is @http.Post {
            handle_create(state, req, who)
          } else {
            handle_list(state)
          }
        SessionDetail =>
          if req.meth is @http.Delete {
            handle_delete(state, who, decoded_id)
          } else {
            handle_detail(state, decoded_id)
          }
        SessionEvents => handle_events(state, req, decoded_id)
        SessionJournal => handle_session_journal(state, decoded_id)
        SessionMessages => handle_messages(state, req, who, decoded_id)
        SessionStop => handle_stop(state, who, decoded_id)
        Retention => handle_retention(state)
        RetentionPrune => handle_retention_prune(state)
        Tools => handle_tools(state)
        ToolProposals => handle_tool_proposals_list(state)
        ToolProposalDetail => handle_tool_proposal_get(state, decoded_id)
        ToolProposalGrant =>
          handle_tool_proposal_grant(state, req, who, decoded_id)
        ToolProposalReject =>
          handle_tool_proposal_reject(state, req, who, decoded_id)
        ToolProposalRevoke =>
          handle_tool_proposal_revoke(state, req, who, decoded_id)
        _ => Ok(reply(404, error_json("no such endpoint")))
      }
      match outcome {
        Ok(reply_value) => send_reply(req, res, reply_value)
        Err(error) => send_api_error(req, res, error)
      }
    }
  }
}

///|
fn dispatch_middleware(state : ServerState) -> @moonback.Middleware {
  @moonback.Middleware(next => {
    (req, res) => {
      let _ = next
      dispatch(state, req, res)
    }
  })
}
