///|
/// API handler tests over real loopback TCP: sessions list/detail/events/messages/stop,
/// retention, owner attribution and visibility, and create/quota/delete through a local
/// launcher with a fake runtime. The fixtures mirror crates/console/tests/common/mod.rs.

///|
const TOKEN : String = "test-token-2f8c1d7a-but-longer"

///|
const TRANSCRIPT : String = "[{\"role\":\"system\",\"content\":\"you are an agent\"}," +
  "{\"role\":\"user\",\"content\":\"tidy the build\"}," +
  "{\"role\":\"assistant\",\"content\":\"{\\\"action\\\":\\\"exec\\\",\\\"shell\\\":\\\"make\\\"}\"}," +
  "{\"role\":\"user\",\"content\":\"\\n[exit 0]\\nbuild ok\"}," +
  "{\"role\":\"user\",\"content\":\"[human] use make -j4\"}," +
  "{\"role\":\"user\",\"content\":\"[turn 1 | 5 msgs | 3s]\"}]"

///|
const LEDGER : String = "{\"id\":1,\"event\":\"start\",\"kind\":\"shell\",\"at\":\"log/tasks/1.log\"}\n" +
  "{\"id\":1,\"event\":\"end\",\"kind\":\"shell\",\"at\":\"log/tasks/1.log\",\"state\":\"done\",\"exit\":0,\"output\":\"\"}\n" +
  "{\"id\":2,\"event\":\"start\",\"kind\":\"agent\",\"at\":\"agents/agent-2\"}\n" +
  "{\"id\":2,\"event\":\"end\",\"kind\":\"agent\",\"at\":\"agents/agent-2\",\"state\":\"cancelled\"}\n"

///|
async fn new_home(prefix : String) -> String {
  let home = @fs.tmpdir(prefix~)
  @fs.mkdir(
    @core.join_path(home, "sessions"),
    recursive=true,
    allow_existing=true,
  )
  home
}

///|
async fn write_at(path : String, text : String) -> Unit {
  match path.rev_find("/") {
    Some(index) => {
      let parent = path[:index].to_owned()
      if parent.length() > 0 {
        @fs.mkdir(parent, recursive=true, allow_existing=true)
      }
    }
    None => ()
  }
  @fs.write_text(path, text)
}

///|
async fn write_session(home : String, id : String) -> Unit {
  let dir = @core.join_path(@core.join_path(home, "sessions"), id)
  write_at(
    dir + "/meta.json",
    "{\"session\":\"" +
    id +
    "\",\"task\":\"tidy the build\",\"turns\":3,\"cost_usd\":0.25,\"status\":\"running\",\"started\":\"epoch:200\"}",
  )
  write_at(dir + "/transcript.json", TRANSCRIPT)
  write_at(dir + "/log/tasks/index.jsonl", LEDGER)
}

///|
fn config_token(home : String) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn config_local(
  home : String,
  command : String,
  key_file : String,
  max_sessions : UInt64,
) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("local")
      "LIMES_LAUNCHER_CMD" => Some(command)
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_MAX_SESSIONS_PER_OWNER" => Some(max_sessions.to_string())
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
async fn with_configured_app(
  config : @core.Config,
  launcher : @launcher.Launcher,
  f : async (UInt16) -> Unit,
) -> Unit {
  let app = build_app_with_config(config, launcher)
  let server = @moonback.listen(host="127.0.0.1", port=0)
  let port = server.local_addr().port
  @async.with_task_group(group => {
    let task = group.spawn(() => app.serve(server))
    f(port)
    task.cancel()
  })
  app.close()
}

///|
fn parse_json(body : String) -> @json.Json {
  @json.parse(body) catch {
    error =>
      abort("response is not JSON: " + body + " (" + error.to_string() + ")")
  }
}

///|
fn as_object(value : @json.Json) -> Map[String, @json.Json] {
  match value {
    @json.Json::Object(fields) => fields
    _ => abort("expected a JSON object, got " + value.stringify())
  }
}

///|
fn as_array(value : @json.Json) -> Array[@json.Json] {
  match value {
    @json.Json::Array(items) => items
    _ => abort("expected a JSON array, got " + value.stringify())
  }
}

///|
fn field_string(fields : Map[String, @json.Json], key : String) -> String {
  match fields.get(key) {
    Some(@json.Json::String(value)) => value
    _ => abort("expected string field " + key)
  }
}

///|
fn field_double(fields : Map[String, @json.Json], key : String) -> Double {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => value
    _ => abort("expected number field " + key)
  }
}

///|
fn field_int(fields : Map[String, @json.Json], key : String) -> Int32 {
  field_double(fields, key).to_int()
}

///|
fn field_bool(fields : Map[String, @json.Json], key : String) -> Bool {
  match fields.get(key) {
    Some(@json.Json::True) => true
    Some(@json.Json::False) => false
    _ => abort("expected bool field " + key)
  }
}

///|
fn field_is_null(fields : Map[String, @json.Json], key : String) -> Bool {
  match fields.get(key) {
    Some(@json.Json::Null) => true
    None => true
    _ => false
  }
}

///|
async fn read_text_or_empty(path : String) -> String {
  @fs.read_text(path) catch {
    _ => ""
  }
}

///|
#cfg(not(platform="windows"))
async fn install_fake_podman(home : String) -> String {
  let root = @core.join_path(home, "fake-podman")
  let bin = root + "/bin"
  let state = root + "/state"
  @fs.mkdir(bin, recursive=true, allow_existing=true)
  @fs.mkdir(state, recursive=true, allow_existing=true)
  let command = bin + "/podman"
  let script =
    #|#!/bin/sh
    #|root=$(dirname "$0")
    #|root=$(dirname "$root")
    #|state="$root/state"
    #|log="$root/invocations.log"
    #|mkdir -p "$state/containers" "$state/ids"
    #|{
    #|  printf 'INVOCATION\n'
    #|  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
    #|  printf 'END\n'
    #|} >> "$log"
    #|sub="${1:-}"
    #|case "$sub" in
    #|  run)
    #|    name=""
    #|    app_label=""
    #|    sess_label=""
    #|    managed_label=""
    #|    prev=""
    #|    for a in "$@"; do
    #|      if [ "$prev" = "--name" ]; then name="$a"; fi
    #|      case "$a" in
    #|        app.kubernetes.io/name=*) app_label="${a#app.kubernetes.io/name=}" ;;
    #|        limes/session=*) sess_label="${a#limes/session=}" ;;
    #|        limes/managed-by=*) managed_label="${a#limes/managed-by=}" ;;
    #|      esac
    #|      prev="$a"
    #|    done
    #|    n=0
    #|    if [ -f "$state/next-id" ]; then n=$(cat "$state/next-id"); fi
    #|    n=$((n + 1))
    #|    printf '%s\n' "$n" > "$state/next-id"
    #|    id="id-$n"
    #|    printf '[{"Id":"%s","State":{"Running":true,"ExitCode":0},"Config":{"Labels":{"app.kubernetes.io/name":"%s","limes/session":"%s","limes/managed-by":"%s"}}}]' "$id" "$app_label" "$sess_label" "$managed_label" > "$state/containers/$name.json"
    #|    printf '%s' "$name" > "$state/ids/$id"
    #|    printf '%s\n' "$id"
    #|    exit 0 ;;
    #|  inspect)
    #|    name=""
    #|    for a in "$@"; do name="$a"; done
    #|    if [ -f "$state/containers/$name.json" ]; then
    #|      cat "$state/containers/$name.json"
    #|      printf '\n'
    #|      exit 0
    #|    fi
    #|    printf 'Error: no such object: %s\n' "$name" >&2
    #|    exit 125 ;;
    #|  rm)
    #|    for a in "$@"; do
    #|      if [ "$a" = "-f" ] || [ "$a" = "rm" ]; then continue; fi
    #|      rm -f "$state/containers/$a.json"
    #|      if [ -f "$state/ids/$a" ]; then
    #|        owner_name=$(cat "$state/ids/$a")
    #|        rm -f "$state/containers/$owner_name.json" "$state/ids/$a"
    #|      fi
    #|    done
    #|    exit 0 ;;
    #|  image) exit 0 ;;
    #|  pull) exit 0 ;;
    #|  *) exit 0 ;;
    #|esac
  @fs.write_text(command, script)
  @fs.chmod(command, 0o755)
  command
}

///|
/// Windows fake runtime: the launcher resolves `.cmd` through `cmd.exe /C`; a tiny batch
/// wrapper delegates argument parsing and state files to Node so JSON quoting and loops are
/// not subject to cmd.exe's batch label/argument rules. It keeps the same state/log layout
/// and inspect JSON as the Unix shell fixture.
#cfg(platform="windows")
async fn install_fake_podman(home : String) -> String {
  let sep = "\\"
  let root = @core.join_path(home, "fake-podman").replace_all(
    old="/",
    new=sep,
  )
  let bin = root + sep + "bin"
  let state = root + sep + "state"
  @fs.mkdir(bin, recursive=true, allow_existing=true)
  @fs.mkdir(state, recursive=true, allow_existing=true)
  let command = bin + sep + "podman.cmd"
  let wrapper =
    #|@echo off
    #|node "%~dp0fake-podman.js" %*
  @fs.write_text(command, wrapper.replace_all(old="\n", new="\r\n"))
  let script =
    #|const fs = require('fs');
    #|const path = require('path');
    #|const root = path.resolve(__dirname, '..');
    #|const state = path.join(root, 'state');
    #|const containers = path.join(state, 'containers');
    #|const ids = path.join(state, 'ids');
    #|fs.mkdirSync(containers, { recursive: true });
    #|fs.mkdirSync(ids, { recursive: true });
    #|const args = process.argv.slice(2);
    #|fs.appendFileSync(path.join(root, 'invocations.log'),
    #|  'INVOCATION\nARG ' + args.join(' ') + '\nEND\n');
    #|const sub = (args[0] || '').toLowerCase();
    #|if (sub === 'run') {
    #|  let name = '';
    #|  let app = '';
    #|  let session = '';
    #|  let managed = '';
    #|  const labels = [
    #|    ['app.kubernetes.io/name=', 23, (v) => { app = v; }],
    #|    ['limes/session=', 14, (v) => { session = v; }],
    #|    ['limes/managed-by=', 17, (v) => { managed = v; }],
    #|  ];
    #|  for (let i = 1; i < args.length; i++) {
    #|    const arg = args[i];
    #|    if (arg === '--name' && i + 1 < args.length) {
    #|      name = args[++i];
    #|    } else if (arg === '--label' && i + 1 < args.length) {
    #|      const label = args[++i];
    #|      for (const [prefix, len, set] of labels) {
    #|        if (label.startsWith(prefix)) set(label.slice(len));
    #|      }
    #|    } else {
    #|      for (const [prefix, len, set] of labels) {
    #|        if (arg.startsWith(prefix)) set(arg.slice(len));
    #|      }
    #|    }
    #|  }
    #|  let n = 0;
    #|  const next = path.join(state, 'next-id');
    #|  if (fs.existsSync(next)) n = parseInt(fs.readFileSync(next, 'utf8').trim(), 10) || 0;
    #|  n += 1;
    #|  fs.writeFileSync(next, String(n));
    #|  const id = 'id-' + n;
    #|  const record = [{
    #|    Id: id,
    #|    State: { Running: true, ExitCode: 0 },
    #|    Config: { Labels: {
    #|      'app.kubernetes.io/name': app,
    #|      'limes/session': session,
    #|      'limes/managed-by': managed,
    #|    } },
    #|  }];
    #|  fs.writeFileSync(path.join(containers, name + '.json'), JSON.stringify(record));
    #|  fs.writeFileSync(path.join(ids, id), name);
    #|  process.stdout.write(id + '\n');
    #|  process.exit(0);
    #|}
    #|if (sub === 'inspect') {
    #|  const name = args.length > 1 ? args[args.length - 1] : '';
    #|  const file = path.join(containers, name + '.json');
    #|  if (!fs.existsSync(file)) {
    #|    process.stderr.write('Error: no such object: ' + name + '\n');
    #|    process.exit(125);
    #|  }
    #|  process.stdout.write(fs.readFileSync(file, 'utf8') + '\n');
    #|  process.exit(0);
    #|}
    #|if (sub === 'rm') {
    #|  for (let i = 1; i < args.length; i++) {
    #|    const a = args[i];
    #|    if (a === '-f' || a === 'rm') continue;
    #|    const cfile = path.join(containers, a + '.json');
    #|    if (fs.existsSync(cfile)) fs.unlinkSync(cfile);
    #|    const idfile = path.join(ids, a);
    #|    if (fs.existsSync(idfile)) {
    #|      const owner = fs.readFileSync(idfile, 'utf8').trim();
    #|      const ofile = path.join(containers, owner + '.json');
    #|      if (owner && fs.existsSync(ofile)) fs.unlinkSync(ofile);
    #|      fs.unlinkSync(idfile);
    #|    }
    #|  }
    #|  process.exit(0);
    #|}
    #|process.exit(0);
  @fs.write_text(bin + sep + "fake-podman.js", script)
  command
}

// --- reads, events, messages, retention -----------------------------------------------------

///|
async test "sessions list, detail, events, messages and retention follow the Rust contract" {
  let home = new_home("limes-console-api")
  write_session(home, "probe")
  let bench = @core.join_path(@core.join_path(home, "sessions"), "bench")
  write_at(
    bench + "/meta.json",
    "{\"session\":\"bench\",\"task\":\"benchmark it\",\"turns\":7,\"cost_usd\":0.5,\"status\":\"done\",\"started\":\"epoch:100\"}",
  )
  // A directory without meta.json and a meta without a session id are not sessions.
  @fs.mkdir(
    @core.join_path(@core.join_path(home, "sessions"), "not-yet"),
    recursive=true,
    allow_existing=true,
  )
  let nameless = @core.join_path(@core.join_path(home, "sessions"), "nameless")
  write_at(nameless + "/meta.json", "{\"turns\":3}")
  let config = config_token(home)
  let launcher = @launcher.Launcher::Noop
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    // GET /api/sessions
    let listed = request_ok(port, "GET", "/api/sessions", token, None, None)
    assert_eq(listed.status, 200)
    assert_eq(header_of(listed, "content-type"), "application/json")
    let rows = as_array(parse_json(listed.body))
    assert_eq(rows.length(), 2)
    let first = as_object(rows[0])
    assert_eq(field_string(first, "session"), "probe")
    assert_eq(field_string(first, "status"), "stopped")
    assert_eq(field_int(first, "turns"), 3)
    assert_eq(field_double(first, "cost_usd"), 0.25)
    assert_eq(field_string(first, "task"), "tidy the build")
    assert_true(field_is_null(first, "owner"))
    assert_eq(field_string(as_object(rows[1]), "session"), "bench")

    // GET /api/sessions/probe
    let detail = request_ok(
      port,
      "GET",
      "/api/sessions/probe",
      token,
      None,
      None,
    )
    assert_eq(detail.status, 200)
    let body = as_object(parse_json(detail.body))
    assert_eq(field_string(body, "session"), "probe")
    assert_eq(field_string(body, "task"), "tidy the build")
    assert_eq(field_string(body, "status"), "stopped")
    assert_eq(field_int(body, "turns"), 3)
    assert_eq(field_int(body, "in_tokens"), 0)
    assert_eq(field_int(body, "out_tokens"), 0)
    assert_eq(field_int(body, "cached_tokens"), 0)
    assert_eq(field_double(body, "cost_usd"), 0.25)
    assert_eq(field_string(body, "started"), "epoch:200")
    assert_true(field_is_null(body, "finished"))
    assert_true(field_is_null(body, "summary"))
    assert_eq(field_bool(body, "running"), false)
    assert_true(field_is_null(body, "owner"))
    assert_true(field_is_null(body, "backend"))
    let caps = as_object(
      match body.get("capabilities") {
        Some(value) => value
        None => abort("missing capabilities")
      },
    )
    assert_eq(field_bool(caps, "send_message"), true)
    assert_eq(field_bool(caps, "stop_command"), false)
    assert_eq(field_bool(caps, "stop_session"), false)
    assert_true(field_is_null(body, "harness"))
    assert_true(field_is_null(body, "component_sha256"))
    let subtasks = as_array(
      match body.get("subtasks") {
        Some(value) => value
        None => abort("missing subtasks")
      },
    )
    assert_eq(subtasks.length(), 2)
    assert_eq(field_string(as_object(subtasks[0]), "kind"), "shell")
    assert_eq(field_string(as_object(subtasks[1]), "kind"), "agent")
    // model_endpoint and diagnostics are omitted when absent.
    assert_true(!body.contains("model_endpoint"))
    assert_true(!body.contains("diagnostics"))

    // GET /api/sessions/nope
    let missing = request_ok(
      port,
      "GET",
      "/api/sessions/nope",
      token,
      None,
      None,
    )
    assert_eq(missing.status, 404)
    assert_eq(
      field_string(as_object(parse_json(missing.body)), "error"),
      "no session with id \"nope\"",
    )

    // GET /api/sessions/probe/events
    let events = request_ok(
      port,
      "GET",
      "/api/sessions/probe/events",
      token,
      None,
      None,
    )
    assert_eq(events.status, 200)
    let rows = as_array(parse_json(events.body))
    assert_eq(rows.length(), 10)
    assert_eq(field_string(as_object(rows[0]), "kind"), "system")
    assert_eq(field_int(as_object(rows[0]), "seq"), 0)
    assert_eq(field_string(as_object(rows[4]), "kind"), "human")
    assert_eq(field_string(as_object(rows[4]), "detail"), "use make -j4")
    for row in rows {
      assert_true(!as_object(row).contains("at"))
    }
    let page = request_ok(
      port,
      "GET",
      "/api/sessions/probe/events?since=4",
      token,
      None,
      None,
    )
    let page_rows = as_array(parse_json(page.body))
    assert_eq(page_rows.length(), 5)
    assert_eq(field_int(as_object(page_rows[0]), "seq"), 5)
    let empty = request_ok(
      port,
      "GET",
      "/api/sessions/probe/events?since=9",
      token,
      None,
      None,
    )
    assert_eq(as_array(parse_json(empty.body)).length(), 0)
    let bad_cursor = request_ok(
      port,
      "GET",
      "/api/sessions/probe/events?since=later",
      token,
      None,
      None,
    )
    assert_eq(bad_cursor.status, 400)
    assert_true(
      field_string(as_object(parse_json(bad_cursor.body)), "error").contains(
        "since",
      ),
    )

    // POST messages appends one line at human/inbox.jsonl and never touches the transcript.
    let transcript_before = read_text_or_empty(
      @core.join_path(
        @core.join_path(@core.join_path(home, "sessions"), "probe"),
        "transcript.json",
      ),
    )
    let sent = request_ok(
      port,
      "POST",
      "/api/sessions/probe/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"please run the tests\"}"),
    )
    assert_eq(sent.status, 200)
    assert_eq(field_bool(as_object(parse_json(sent.body)), "ok"), true)
    let sent2 = request_ok(
      port,
      "POST",
      "/api/sessions/probe/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"and then stop\"}"),
    )
    assert_eq(sent2.status, 200)
    let inbox_path = @session.human_inbox_for(home, "probe")
    assert_eq(
      read_text_or_empty(inbox_path),
      "please run the tests\nand then stop\n",
    )
    let transcript_after = read_text_or_empty(
      @core.join_path(
        @core.join_path(@core.join_path(home, "sessions"), "probe"),
        "transcript.json",
      ),
    )
    assert_eq(transcript_before, transcript_after)

    // Bad message bodies are 400 JSON and write nothing; a valid body for a missing session is 404.
    for
      bad in [
        "{\"text\":\"\"}", "{\"text\":\"   \"}", "{\"text\":\"two\\nlines\"}", "{}",
        "this is not JSON",
      ] {
      let response = request_ok(
        port,
        "POST",
        "/api/sessions/probe/messages",
        token,
        Some("application/json"),
        Some(bad),
      )
      assert_eq(response.status, 400)
      assert_true(
        as_object(parse_json(response.body)).contains("error"),
        msg="body " + bad,
      )
    }
    // A body without the JSON content type is refused with the extractor message.
    let wrong_type = request_ok(
      port,
      "POST",
      "/api/sessions/probe/messages",
      token,
      Some("text/plain"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(wrong_type.status, 400)
    assert_true(
      field_string(as_object(parse_json(wrong_type.body)), "error").contains(
        "Content-Type: application/json",
      ),
    )
    let missing_session = request_ok(
      port,
      "POST",
      "/api/sessions/nope/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"hello\"}"),
    )
    assert_eq(missing_session.status, 404)

    // POST stop without a host.pid is a 409 naming host.pid, and writes no stop file.
    let stop = request_ok(
      port,
      "POST",
      "/api/sessions/probe/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(stop.status, 409)
    let stop_error = field_string(as_object(parse_json(stop.body)), "error")
    assert_true(stop_error.contains("no running host"))
    assert_true(stop_error.contains("host.pid"))

    // No launcher configured: create and delete are 501 and start nothing.
    let create = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"x\"}"),
    )
    assert_eq(create.status, 501)
    assert_true(
      field_string(as_object(parse_json(create.body)), "error").contains(
        "this deployment does not start sessions",
      ),
    )
    let delete = request_ok(
      port,
      "DELETE",
      "/api/sessions/probe",
      token,
      None,
      None,
    )
    assert_eq(delete.status, 501)

    // Traversal ids are refused before any filesystem access.
    for
      path in [
        "/api/sessions/..%2f..%2fetc/events", "/api/sessions/..%2foutside%2fevil",
        "/api/sessions/%2e%2e/events", "/api/sessions/%00/events",
      ] {
      let response = request_ok(port, "GET", path, token, None, None)
      assert_eq(response.status, 400, msg=path)
      assert_true(!response.body.contains("TOP-SECRET"), msg=path)
    }

    // Retention: report and prune are available to any token holder, with retention
    // disabled (days = 0).
    let report = request_ok(port, "GET", "/api/retention", token, None, None)
    assert_eq(report.status, 200)
    let report_body = as_object(parse_json(report.body))
    assert_eq(field_int(report_body, "days"), 0)
    assert_eq(field_bool(report_body, "enabled"), false)
    assert_eq(
      as_array(
        match report_body.get("candidates") {
          Some(v) => v
          None => abort("missing candidates")
        },
      ).length(),
      0,
    )
    assert_eq(
      field_string(report_body, "root"),
      @core.join_path(home, "ephemeral"),
    )
    let prune = request_ok(
      port,
      "POST",
      "/api/retention/prune",
      token,
      None,
      None,
    )
    assert_eq(prune.status, 200)
    let prune_body = as_object(parse_json(prune.body))
    assert_eq(field_int(prune_body, "bytes_freed"), 0)
    assert_eq(
      as_array(
        match prune_body.get("removed") {
          Some(v) => v
          None => abort("missing removed")
        },
      ).length(),
      0,
    )
    // The session record is still there after a prune.
    assert_true(
      read_text_or_empty(
        @core.join_path(
          @core.join_path(@core.join_path(home, "sessions"), "probe"),
          "meta.json",
        ),
      ).contains("probe"),
    )
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- single token, all sessions visible -----------------------------------------------------

///|
async test "one token sees every session and launch-only record; owner is attribution only" {
  let home = new_home("limes-console-visibility")
  // A CLI session (no launch record, so owner null), a session owned by alice, and a
  // launch-only record owned by bob with no local session directory.
  write_session(home, "cli-session")
  // Give the older CLI session a distinct start time so the newest-first order is not a
  // tie-break between ids.
  write_at(
    @core.join_path(@core.join_path(home, "sessions"), "cli-session") +
    "/meta.json",
    "{\"session\":\"cli-session\",\"task\":\"cli task\",\"turns\":1,\"cost_usd\":0.0,\"status\":\"done\",\"started\":\"epoch:100\"}",
  )
  write_session(home, "alice-session")
  files_append_launch(
    home, "{\"ts\":100,\"session\":\"alice-session\",\"backend\":\"local\",\"task\":\"alice's build\",\"containers\":[\"limes-alice-session\",\"limes-alice-session-gateway\"],\"owner\":\"alice\"}",
  )
  files_append_launch(
    home, "{\"ts\":300,\"session\":\"bob-launch\",\"backend\":\"local\",\"task\":\"bob's pod\",\"containers\":[\"limes-bob-launch\"],\"owner\":\"bob\"}",
  )
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // The token holder sees all three, newest first, with the recorded owner exposed.
    let listed = request_ok(port, "GET", "/api/sessions", token, None, None)
    assert_eq(listed.status, 200)
    let rows = as_array(parse_json(listed.body))
    assert_eq(rows.length(), 3)
    let bob_row = as_object(rows[0])
    assert_eq(field_string(bob_row, "session"), "bob-launch")
    assert_eq(field_string(bob_row, "owner"), "bob")
    assert_eq(field_string(bob_row, "task"), "bob's pod")
    let alice_row = as_object(rows[1])
    assert_eq(field_string(alice_row, "session"), "alice-session")
    assert_eq(field_string(alice_row, "owner"), "alice")
    let cli_row = as_object(rows[2])
    assert_eq(field_string(cli_row, "session"), "cli-session")
    assert_true(field_is_null(cli_row, "owner"))
    // Detail works for another owner's session, a launch-only record, and an ownerless one.
    let alice = request_ok(
      port,
      "GET",
      "/api/sessions/alice-session",
      token,
      None,
      None,
    )
    assert_eq(alice.status, 200)
    let alice_body = as_object(parse_json(alice.body))
    assert_eq(field_string(alice_body, "owner"), "alice")
    assert_eq(field_string(alice_body, "task"), "tidy the build")
    let bob = request_ok(
      port,
      "GET",
      "/api/sessions/bob-launch",
      token,
      None,
      None,
    )
    assert_eq(bob.status, 200)
    let bob_body = as_object(parse_json(bob.body))
    assert_eq(field_string(bob_body, "owner"), "bob")
    assert_eq(field_string(bob_body, "task"), "bob's pod")
    assert_eq(field_string(bob_body, "status"), "unknown")
    let cli = request_ok(
      port,
      "GET",
      "/api/sessions/cli-session",
      token,
      None,
      None,
    )
    assert_eq(cli.status, 200)
    assert_true(field_is_null(as_object(parse_json(cli.body)), "owner"))
    // Events follow the same visibility: another owner's session has its timeline and a
    // launch-only record answers an empty timeline.
    let alice_events = request_ok(
      port,
      "GET",
      "/api/sessions/alice-session/events",
      token,
      None,
      None,
    )
    assert_eq(alice_events.status, 200)
    assert_eq(as_array(parse_json(alice_events.body)).length(), 10)
    let bob_events = request_ok(
      port,
      "GET",
      "/api/sessions/bob-launch/events",
      token,
      None,
      None,
    )
    assert_eq(bob_events.status, 200)
    assert_eq(as_array(parse_json(bob_events.body)).length(), 0)
    // Messages are writable on another owner's session and on an ownerless CLI session.
    let to_alice = request_ok(
      port,
      "POST",
      "/api/sessions/alice-session/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"from the operator\"}"),
    )
    assert_eq(to_alice.status, 200, msg=to_alice.body)
    assert_eq(
      read_text_or_empty(@session.human_inbox_for(home, "alice-session")),
      "from the operator\n",
    )
    let to_cli = request_ok(
      port,
      "POST",
      "/api/sessions/cli-session/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"cli hello\"}"),
    )
    assert_eq(to_cli.status, 200, msg=to_cli.body)
    // Malformed ids stay a 400 and nonexistent ids stay the same 404.
    for path in ["/api/sessions/..%2f..%2fetc", "/api/sessions/%00/events"] {
      let bad = request_ok(port, "GET", path, token, None, None)
      assert_eq(bad.status, 400, msg=path)
    }
    let missing = request_ok(
      port,
      "GET",
      "/api/sessions/nope",
      token,
      None,
      None,
    )
    assert_eq(missing.status, 404)
    assert_eq(
      field_string(as_object(parse_json(missing.body)), "error"),
      "no session with id \"nope\"",
    )
    // A missing bearer token is still refused on an existing owner's session: auth runs
    // before the handler, so there is no unauthenticated session read.
    let anonymous = request_ok(
      port,
      "GET",
      "/api/sessions/alice-session",
      None,
      None,
      None,
    )
    assert_eq(anonymous.status, 401)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- create / quota / delete through a local launcher ---------------------------------------

///|
async test "create, quota, message and delete work through a local launcher" {
  let home = new_home("limes-console-local")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  let config = config_local(home, command, key_file, 1UL)
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"hello\",\"session\":\"alpha\"}"),
    )
    assert_eq(created.status, 201, msg=created.body)
    let handle = as_object(parse_json(created.body))
    assert_eq(field_string(handle, "session"), "alpha")
    assert_eq(field_string(handle, "backend"), "local")
    let containers = as_array(
      match handle.get("containers") {
        Some(value) => value
        None => abort("missing containers")
      },
    )
    assert_eq(containers.length(), 2)
    // Session quota of 1: the second start is a 409 naming the limit and the count.
    let second = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"second\"}"),
    )
    assert_eq(second.status, 409, msg=second.body)
    let quota_error = field_string(as_object(parse_json(second.body)), "error")
    assert_true(quota_error.contains("session quota reached"))
    assert_true(quota_error.contains("limit 1"))
    // Bad create bodies: empty task 400, traversal id 400. (The launcher is configured,
    // so body validation runs before the launcher.)
    let empty_task = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"   \"}"),
    )
    assert_eq(empty_task.status, 400)
    let bad_id = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"x\",\"session\":\"../x\"}"),
    )
    assert_eq(bad_id.status, 400)
    assert_true(
      field_string(as_object(parse_json(bad_id.body)), "error").contains(
        "is invalid",
      ),
    )

    // A local launched session gets messages through the launcher-created human channel.
    let sent = request_ok(
      port,
      "POST",
      "/api/sessions/alpha/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"hello agent\"}"),
    )
    assert_eq(sent.status, 200, msg=sent.body)
    assert_eq(
      read_text_or_empty(
        @core.join_path(
          @core.join_path(@core.join_path(home, "human"), "alpha"),
          "inbox.jsonl",
        ),
      ),
      "hello agent\n",
    )

    // DELETE stops the containers this console started and records the stop marker.
    let deleted = request_ok(
      port,
      "DELETE",
      "/api/sessions/alpha",
      token,
      None,
      None,
    )
    assert_eq(deleted.status, 200, msg=deleted.body)
    let stopped = as_object(parse_json(deleted.body))
    assert_eq(field_bool(stopped, "ok"), true)
    assert_eq(field_string(stopped, "session"), "alpha")
    assert_eq(field_string(stopped, "backend"), "local")
    assert_eq(
      as_array(
        match stopped.get("stopped") {
          Some(value) => value
          None => abort("missing stopped")
        },
      ).length(),
      2,
    )
    let launches = files_launch_rows(home).join("\n")
    assert_true(launches.contains("\"session\":\"alpha\""))
    assert_true(launches.contains("\"stopped_at\":"))
    assert_true(launches.contains("\"owner\":\"person\""))
  })
  // Existing ids are conflicts without an existence oracle: a launch row (whatever its
  // owner), a session directory with meta.json, and an owner file each answer 409.
  files_append_launch(
    home, "{\"ts\":300,\"session\":\"alice-existing\",\"backend\":\"local\",\"task\":\"alice's build\",\"containers\":[\"limes-alice-existing\"],\"owner\":\"alice\"}",
  )
  write_session(home, "cli-meta")
  write_at(home + "/sessions/owned-by-alice/owner", "alice\n")
  // With the quota unlimited, an existing explicit id is refused as a conflict and a fresh
  // id still starts (the record is never adopted or reused).
  let open_config = config_local(home, command, key_file, 0UL)
  let open_launcher = match
    @launcher.launcher_from_config(
      launcher_settings_from(open_config),
      open_config.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(open_config, open_launcher, port => {
    let token = Some(TOKEN)
    let duplicate = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"again\",\"session\":\"alpha\"}"),
    )
    assert_eq(duplicate.status, 409, msg=duplicate.body)
    assert_true(
      field_string(as_object(parse_json(duplicate.body)), "error").contains(
        "already exists",
      ),
    )
    // Another owner's launch record is a 409 too, not a 404, and is visible through GET.
    let other_owner = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"again\",\"session\":\"alice-existing\"}"),
    )
    assert_eq(other_owner.status, 409, msg=other_owner.body)
    assert_true(
      field_string(as_object(parse_json(other_owner.body)), "error").contains(
        "already exists",
      ),
    )
    let visible_other = request_ok(
      port,
      "GET",
      "/api/sessions/alice-existing",
      token,
      None,
      None,
    )
    assert_eq(visible_other.status, 200, msg=visible_other.body)
    assert_eq(
      field_string(as_object(parse_json(visible_other.body)), "owner"),
      "alice",
    )
    // A CLI session directory with meta.json is a conflict.
    let meta_conflict = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"again\",\"session\":\"cli-meta\"}"),
    )
    assert_eq(meta_conflict.status, 409, msg=meta_conflict.body)
    assert_true(
      field_string(as_object(parse_json(meta_conflict.body)), "error").contains(
        "a session record with id \"cli-meta\" already exists",
      ),
    )
    // An owner file is a conflict naming its owner.
    let owner_conflict = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"again\",\"session\":\"owned-by-alice\"}"),
    )
    assert_eq(owner_conflict.status, 409, msg=owner_conflict.body)
    assert_true(
      field_string(as_object(parse_json(owner_conflict.body)), "error").contains(
        "already belongs to \"alice\"",
      ),
    )
    let beta = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"beta\",\"session\":\"beta\"}"),
    )
    assert_eq(beta.status, 201, msg=beta.body)
  })
  // Every control action was appended to the console_audit table.
  let audit = files_audit_rows(home)
  let mut saw_launch_action = false
  let mut saw_message_action = false
  let mut saw_stop_action = false
  for row in audit {
    if row.action == "launch" {
      saw_launch_action = true
    }
    if row.action == "message" {
      saw_message_action = true
    }
    if row.action == "stop" {
      saw_stop_action = true
    }
  }
  assert_true(saw_launch_action)
  assert_true(saw_message_action)
  assert_true(saw_stop_action)
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
fn config_k8s(
  home : String,
  command : String,
  key_file : String,
  human_pvc : String?,
) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("k8s")
      "LIMES_LAUNCHER_CMD" => Some(command)
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_LAUNCHER_HUMAN_PVC" =>
        match human_pvc {
          Some(value) => Some(value)
          None => None
        }
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

// --- k8s human channel and quota failures ---------------------------------------------------

///|
async test "k8s messages follow the shared human claim rules" {
  let home = new_home("limes-console-k8s-msg")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  let record = fn(session : String, extra : String) -> String {
    "{\"ts\":100,\"session\":\"" +
    session +
    "\",\"backend\":\"k8s\",\"task\":\"pod task\",\"containers\":[\"limes-" +
    session +
    "\"],\"owner\":\"operator\"" +
    extra +
    "}"
  }
  files_append_launch(
    home,
    record("claimed-pod", ",\"human_claim\":\"limes-human\""),
  )
  files_append_launch(home, record("no-claim-pod", ""))
  files_append_launch(
    home,
    record("stopped-pod", ",\"human_claim\":\"limes-human\",\"stopped_at\":200"),
  )
  let config_with_claim = config_k8s(
    home,
    command,
    key_file,
    Some("limes-human"),
  )
  let launcher = match
    @launcher.launcher_from_config(
      launcher_settings_from(config_with_claim),
      config_with_claim.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config_with_claim, launcher, port => {
    let token = Some(TOKEN)
    // A matching claim reaches the shared human channel.
    let sent = request_ok(
      port,
      "POST",
      "/api/sessions/claimed-pod/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"hello pod\"}"),
    )
    assert_eq(sent.status, 200, msg=sent.body)
    assert_eq(
      read_text_or_empty(
        @core.join_path(
          @core.join_path(@core.join_path(home, "human"), "claimed-pod"),
          "inbox.jsonl",
        ),
      ),
      "hello pod\n",
    )
    // No human_claim in the record: the Pod's channel is a private emptyDir.
    let no_claim = request_ok(
      port,
      "POST",
      "/api/sessions/no-claim-pod/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(no_claim.status, 501, msg=no_claim.body)
    let no_claim_error = field_string(
      as_object(parse_json(no_claim.body)),
      "error",
    )
    assert_true(no_claim_error.contains("no human_claim"))
    assert_true(no_claim_error.contains("private emptyDir"))
    // A stopped Pod is a 409 before the claim check.
    let stopped = request_ok(
      port,
      "POST",
      "/api/sessions/stopped-pod/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(stopped.status, 409, msg=stopped.body)
    assert_true(
      field_string(as_object(parse_json(stopped.body)), "error").contains(
        "marked stopped",
      ),
    )
    // Soft stop is never available for a Pod: the host pid is in another PID namespace.
    let soft_stop = request_ok(
      port,
      "POST",
      "/api/sessions/claimed-pod/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(soft_stop.status, 501, msg=soft_stop.body)
    let soft_error = field_string(
      as_object(parse_json(soft_stop.body)),
      "error",
    )
    assert_true(soft_error.contains("soft stop needs the host process"))
    assert_true(soft_error.contains("DELETE /api/sessions/claimed-pod"))
  })
  // The console without LIMES_LAUNCHER_HUMAN_PVC cannot reach a claimed Pod.
  let config_no_claim = config_k8s(home, command, key_file, None)
  let launcher_no_claim = match
    @launcher.launcher_from_config(
      launcher_settings_from(config_no_claim),
      config_no_claim.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config_no_claim, launcher_no_claim, port => {
    let response = request_ok(
      port,
      "POST",
      "/api/sessions/claimed-pod/messages",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(response.status, 501, msg=response.body)
    let error = field_string(as_object(parse_json(response.body)), "error")
    assert_true(error.contains("LIMES_LAUNCHER_HUMAN_PVC unset"))
  })
  // A different configured claim is not the Pod's claim: refuse rather than write nowhere.
  let config_other_claim = config_k8s(
    home,
    command,
    key_file,
    Some("other-claim"),
  )
  let launcher_other = match
    @launcher.launcher_from_config(
      launcher_settings_from(config_other_claim),
      config_other_claim.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config_other_claim, launcher_other, port => {
    let response = request_ok(
      port,
      "POST",
      "/api/sessions/claimed-pod/messages",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(response.status, 501, msg=response.body)
    let error = field_string(as_object(parse_json(response.body)), "error")
    assert_true(error.contains("shares with the Pod"))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- spend quota and failed starts ----------------------------------------------------------

///|
async test "spend quota refuses with 403 and failed starts are audited" {
  let home = new_home("limes-console-spend")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  // Attributed spend of $2.50 for the person; unattributed and other owners' lines are skipped.
  write_at(
    @core.join_path(@core.join_path(home, "audit"), "usage.jsonl"),
    "{\"cost_usd\":2.5,\"owner\":\"person\"}\n" +
    "{\"cost_usd\":9.0}\n" +
    "{\"cost_usd\":9.0,\"owner\":\"someone-else\"}\n",
  )
  let config = config_local(home, command, key_file, 0UL)
  config.max_spend_usd_per_owner = 1.0
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    let denied = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"spendy\"}"),
    )
    assert_eq(denied.status, 403, msg=denied.body)
    let error = field_string(as_object(parse_json(denied.body)), "error")
    assert_true(error.contains("spend quota reached"))
    assert_true(error.contains("$2.50"))
    assert_true(error.contains("limit of $1.00"))
    assert_true(error.contains("LIMES_MAX_SPEND_USD_PER_OWNER"))
    // Nothing started and no launch row was written.
    assert_eq(files_launch_rows(home).length(), 0)
    assert_true(!@fs.exists(@core.join_path(home, "launches.jsonl")))
    // A failed start with an explicit id is audited as not ok; one without an id is not.
    let explicit = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"spendy\",\"session\":\"gamma\"}"),
    )
    assert_eq(explicit.status, 403)
    let _ = explicit
  })
  // An explicit id on a start that fails (runtime missing) leaves an audit row with ok=false
  // and writes no launch record.
  let broken_config = config_local(
    home,
    home + "/no-such-runtime",
    key_file,
    0UL,
  )
  let broken_launcher = match
    @launcher.launcher_from_config(
      launcher_settings_from(broken_config),
      broken_config.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(broken_config, broken_launcher, port => {
    let failed = request_ok(
      port,
      "POST",
      "/api/sessions",
      Some(TOKEN),
      Some("application/json"),
      Some("{\"task\":\"x\",\"session\":\"delta\"}"),
    )
    assert_eq(failed.status, 500, msg=failed.body)
    assert_true(
      field_string(as_object(parse_json(failed.body)), "error").contains(
        "could not start the session",
      ),
    )
  })
  let audit = files_audit_rows(home)
  let mut saw_delta_failure = false
  for row in audit {
    if row.action == "launch" && row.session == "delta" && !row.ok {
      saw_delta_failure = true
    }
  }
  assert_true(
    saw_delta_failure,
    msg="audit rows: " + audit.length().to_string(),
  )
  assert_eq(files_launch_rows(home).length(), 0)
  assert_true(!@fs.exists(@core.join_path(home, "launches.jsonl")))
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- launcher settings mapping --------------------------------------------------------------

///|
test "launcher_settings_from maps every launcher field" {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some("mapping-token")
      "LIMES_LAUNCHER" => Some("kiri")
      "LIMES_PROVIDER_KEY_FILE" => Some("/run/key")
      "LIMES_LAUNCHER_USER" => Some("1001:1001")
      "LIMES_LAUNCHER_SELINUX" => Some("on")
      "LIMES_LAUNCHER_PULL" => Some("always")
      "LIMES_LAUNCHER_IMAGE" => Some("img:1")
      "LIMES_LAUNCHER_CMD" => Some("/opt/kiri")
      "LIMES_LAUNCHER_API_BASE" => Some("http://x/v1")
      "LIMES_LAUNCHER_API_STYLE" => Some("openai")
      "LIMES_LAUNCHER_HUMAN_PVC" => Some("limes-human")
      "LIMES_LAUNCHER_STATE_PVC" => Some("limes-state")
      "LIMES_LAUNCHER_NAMESPACE" => Some("limes-ns")
      _ => None
    }
  }
  let config = match @core.Config::from_source(get, Some("/home/test")) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
  let settings = launcher_settings_from(config)
  // kiri is an alias for local with the kiri runtime profile.
  assert_eq(settings.backend.as_str(), "local")
  assert_eq(settings.profile.as_str(), "kiri")
  assert_eq(settings.command, "/opt/kiri")
  assert_eq(settings.image, "img:1")
  assert_eq(settings.provider_key_file, Some("/run/key"))
  assert_eq(settings.kube_namespace, Some("limes-ns"))
  assert_eq(settings.api_base, Some("http://x/v1"))
  assert_eq(settings.api_style, Some("openai"))
  assert_eq(settings.human_pvc, Some("limes-human"))
  assert_eq(settings.state_pvc, Some("limes-state"))
  assert_eq(settings.user, "1001:1001")
  assert_eq(settings.selinux.as_str(), "on")
  assert_eq(settings.pull.as_str(), "always")
  // k8s keeps its backend and namespace.
  let k8s_get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some("mapping-token")
      "LIMES_LAUNCHER" => Some("k8s")
      "LIMES_PROVIDER_KEY_FILE" => Some("/run/key")
      "LIMES_LAUNCHER_NAMESPACE" => Some("limes-ns")
      _ => None
    }
  }
  let k8s_config = match
    @core.Config::from_source(k8s_get, Some("/home/test")) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
  let k8s_settings = launcher_settings_from(k8s_config)
  assert_eq(k8s_settings.backend.as_str(), "k8s")
  assert_eq(k8s_settings.kube_namespace, Some("limes-ns"))
  assert_eq(k8s_settings.profile.as_str(), "podman")
  // none maps to Disabled.
  let none_get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some("mapping-token")
      _ => None
    }
  }
  let none_config = match
    @core.Config::from_source(none_get, Some("/home/test")) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
  assert_eq(launcher_settings_from(none_config).backend.as_str(), "none")
}

// --- body bounds and 64 KiB field limits -----------------------------------------------------

///|
fn repeat_text(ch : String, count : Int32) -> String {
  let builder = StringBuilder(capacity=count * ch.length())
  for _ in 0..<count {
    builder.write_string(ch)
  }
  builder.to_string()
}

///|
async test "messages use a 2 MiB raw body bound with the 64 KiB field limit" {
  let home = new_home("limes-console-limits")
  write_session(home, "demo")
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    let exact = repeat_text("a", 65536)
    // An exactly-64 KiB text is valid: the JSON envelope is larger than 64 KiB, so the raw
    // bound must not be the field limit.
    let ok = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"" + exact + "\"}"),
    )
    assert_eq(ok.status, 200, msg=ok.body)
    assert_eq(
      read_text_or_empty(@session.human_inbox_for(home, "demo")),
      exact + "\n",
    )
    // 65537 bytes is one byte over the field limit.
    let over = repeat_text("a", 65537)
    let too_long = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"" + over + "\"}"),
    )
    assert_eq(too_long.status, 413, msg=too_long.body)
    assert_eq(
      field_string(as_object(parse_json(too_long.body)), "error"),
      "text must be at most 65536 bytes",
    )
    // The limit is bytes, not characters: 32769 two-byte characters are 65538 bytes.
    let multibyte = repeat_text("é", 32769)
    let too_long_mb = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"" + multibyte + "\"}"),
    )
    assert_eq(too_long_mb.status, 413, msg=too_long_mb.body)
    // A newline over the limit is refused for being a newline (validation before length).
    let newline = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some("{\"text\":\"" + exact + "\\n\"}"),
    )
    assert_eq(newline.status, 400, msg=newline.body)
    assert_true(
      field_string(as_object(parse_json(newline.body)), "error").contains(
        "newlines",
      ),
    )
    // A huge body that is not JSON is a parse error (400), not a size refusal.
    let huge_non_json = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some(repeat_text("x", 70000)),
    )
    assert_eq(huge_non_json.status, 400, msg=huge_non_json.body)
    assert_true(
      field_string(as_object(parse_json(huge_non_json.body)), "error").contains(
        "Failed to parse the request body as JSON",
      ),
    )
    // A 70 KiB body with a small text is accepted (unknown fields are ignored).
    let padded = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some(
        "{\"text\":\"padded ok\",\"pad\":\"" + repeat_text("p", 70000) + "\"}",
      ),
    )
    assert_eq(padded.status, 200, msg=padded.body)
    // Past axum's 2 MiB default body limit the extractor refuses before parsing.
    let beyond = request_ok(
      port,
      "POST",
      "/api/sessions/demo/messages",
      token,
      Some("application/json"),
      Some(
        "{\"text\":\"hi\",\"pad\":\"" +
        repeat_text("p", 2 * 1024 * 1024 + 16) +
        "\"}",
      ),
    )
    assert_eq(beyond.status, 400, msg=beyond.body)
    let beyond_error = field_string(as_object(parse_json(beyond.body)), "error")
    assert_true(beyond_error.contains("length limit exceeded"))
    // The inbox only holds the accepted messages, one per line.
    let inbox = read_text_or_empty(@session.human_inbox_for(home, "demo"))
    assert_true(inbox.has_prefix(exact + "\npadded ok\n"))
    assert_eq(inbox.length(), 65536 + 1 + 10)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- socket launcher: soft stop and capabilities ---------------------------------------------

///|
fn config_socket(
  home : String,
  key_file : String,
  profile : String,
) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("socket")
      "LIMES_LAUNCHER_PROFILE" => Some(profile)
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_LAUNCHER_HOST_HOME" => Some(home)
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn test_server_state(config : @core.Config) -> ServerState {
  {
    config,
    launcher: @launcher.Launcher::Noop,
    mcp: @core.McpControl::disabled(),
    mcp_signature: None,
    provider: @core.ProviderControl::disabled(),
    legacy_echo: false,
  }
}

///|
fn test_launch_record(
  session : String,
  backend : String,
  containers : Array[String],
) -> @launcher.LaunchRecord {
  {
    ts: 100,
    session,
    backend,
    task: "a socket task",
    containers,
    owner: Some("person"),
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
}

///|
async test "socket: stop_command capability is true for running socket sessions, false for k8s" {
  let home = new_home("limes-console-socket-caps")
  let key_file = home + "/provider.key"
  let socket_config = config_socket(home, key_file, "docker")
  let settings = launcher_settings_from(socket_config)
  assert_eq(settings.backend is @launcher.LauncherBackend::Socket, true)
  assert_eq(settings.profile is @launcher.RuntimeProfile::Docker, true)
  let launcher = match
    @launcher.launcher_from_config(settings, socket_config.home) {
    Ok(value) => value
    Err(error) => abort("launcher: " + error)
  }
  assert_true(launcher is @launcher.Launcher::Socket(_))
  let socket_state = test_server_state(socket_config)
  let socket_record = test_launch_record("socket-caps", "local", [
    "limes-socket-caps", "limes-socket-caps-gateway",
  ])
  // Running + a local session directory: the socket launcher can reach the agent.
  let caps = session_capabilities(socket_state, Some(socket_record), true, true)
  assert_eq(caps.stop_command, true)
  assert_eq(caps.send_message, true)
  assert_eq(caps.stop_session, true)
  assert_eq(
    session_capabilities(socket_state, Some(socket_record), false, true).stop_command,
    false,
  )
  assert_eq(
    session_capabilities(socket_state, Some(socket_record), true, false).stop_command,
    false,
  )
  // A Kubernetes Pod's PID namespace is unreachable: soft stop is never offered.
  let k8s_config = config_k8s(home, "kubectl", key_file, Some("limes-human"))
  let k8s_state = test_server_state(k8s_config)
  let k8s_record = test_launch_record("k8s-caps", "k8s", ["limes-k8s-caps"])
  let k8s_caps = session_capabilities(k8s_state, Some(k8s_record), true, true)
  assert_eq(k8s_caps.stop_command, false)
  assert_eq(k8s_caps.stop_session, true)
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "socket: stop soft-stops the agent through the Engine API and audits it" {
  let home = new_home("limes-console-socket-stop")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  files_append_launch(
    home, "{\"ts\":100,\"session\":\"socket-stop\",\"backend\":\"local\",\"task\":\"socket task\",\"containers\":[\"limes-socket-stop\",\"limes-socket-stop-gateway\"],\"owner\":\"operator\"}",
  )
  files_append_launch(
    home, "{\"ts\":101,\"session\":\"socket-gone\",\"backend\":\"local\",\"task\":\"socket task\",\"containers\":[\"limes-socket-gone\",\"limes-socket-gone-gateway\"],\"owner\":\"operator\"}",
  )
  files_append_launch(
    home, "{\"ts\":102,\"session\":\"socket-fallback\",\"backend\":\"local\",\"task\":\"socket task\",\"containers\":[],\"owner\":\"operator\"}",
  )
  let config = config_socket(home, key_file, "docker")
  let settings = launcher_settings_from(config)
  let requests : Array[String] = []
  let statuses : Array[Int32] = [204]
  let exchange = async fn(
    request : @launcher.SocketRequest,
  ) -> Result[@launcher.SocketResponse, String] {
    let _ = @async.sleep(0)
    requests.push(request.verb + " " + request.path)
    Ok(@launcher.SocketResponse::{
      status: statuses[0],
      body: "{\"message\":\"container is not running\"}",
    })
  }
  let launcher = @launcher.Launcher::Socket(
    @launcher.SocketLauncher::with_exchange(
      settings,
      home,
      @core.join_path(home, "audit/usage.jsonl"),
      exchange,
    ),
  )
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    // A running socket session: SIGUSR1 to the recorded agent container, 200 and audit ok.
    let ok = request_ok(
      port,
      "POST",
      "/api/sessions/socket-stop/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(ok.status, 200, msg=ok.body)
    assert_eq(field_bool(as_object(parse_json(ok.body)), "ok"), true)
    assert_eq(requests.length(), 1)
    assert_eq(
      requests[0],
      "POST /containers/limes-socket-stop/kill?signal=SIGUSR1",
    )
    // A container that is no longer running is a 409 pointing at DELETE, not a 500.
    statuses[0] = 409
    let gone = request_ok(
      port,
      "POST",
      "/api/sessions/socket-gone/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(gone.status, 409, msg=gone.body)
    let gone_error = field_string(as_object(parse_json(gone.body)), "error")
    assert_true(gone_error.contains("not running"))
    assert_true(gone_error.contains("DELETE /api/sessions/socket-gone"))
    assert_eq(requests.length(), 2)
    assert_eq(
      requests[1],
      "POST /containers/limes-socket-gone/kill?signal=SIGUSR1",
    )
    // No launch record (a session this console did not start) is refused before any
    // Engine API call: the socket launcher does not know an agent container to signal.
    let orphan = request_ok(
      port,
      "POST",
      "/api/sessions/socket-orphan/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(orphan.status, 409, msg=orphan.body)
    let orphan_error = field_string(as_object(parse_json(orphan.body)), "error")
    assert_true(orphan_error.contains("no launch record"))
    assert_true(orphan_error.contains("console.db"))
    assert_true(orphan_error.contains("DELETE /api/sessions/socket-orphan"))
    assert_eq(requests.length(), 2)
    // A record without `containers` falls back to the deterministic session names:
    // limes-<session> is the agent (and the first of the pair).
    statuses[0] = 204
    let fallback = request_ok(
      port,
      "POST",
      "/api/sessions/socket-fallback/stop",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(fallback.status, 200, msg=fallback.body)
    assert_eq(requests.length(), 3)
    assert_eq(
      requests[2],
      "POST /containers/limes-socket-fallback/kill?signal=SIGUSR1",
    )
  })
  assert_true(files_audited(home, "stop", "socket-stop", true))
  assert_true(files_audited(home, "stop", "socket-gone", false))
  assert_true(files_audited(home, "stop", "socket-fallback", true))
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "create with provider writes the override before launch and validates it" {
  let home = new_home("limes-console-create-provider")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let command = install_fake_podman(home)
  let config = config_local(home, command, key_file, 10UL)
  let launcher = match
    @launcher.launcher_from_config(launcher_settings_from(config), config.home) {
    Ok(launcher) => launcher
    Err(error) => abort("launcher: " + error)
  }
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    let p1 = request_ok(
      port,
      "POST",
      "/api/providers",
      token,
      Some("application/json"),
      Some("{\"name\":\"p1\",\"base_url\":\"http://127.0.0.1:9/v1\"}"),
    )
    assert_eq(p1.status, 201, msg=p1.body)
    let p2 = request_ok(
      port,
      "POST",
      "/api/providers",
      token,
      Some("application/json"),
      Some("{\"name\":\"p2\",\"base_url\":\"http://127.0.0.1:8/v1\"}"),
    )
    assert_eq(p2.status, 201, msg=p2.body)
    let disabled = request_ok(
      port,
      "PUT",
      "/api/providers/p2",
      token,
      Some("application/json"),
      Some("{\"enabled\":false}"),
    )
    assert_eq(disabled.status, 200, msg=disabled.body)

    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"with provider\",\"session\":\"picked\",\"provider\":\"p1\"}",
      ),
    )
    assert_eq(created.status, 201, msg=created.body)
    assert_eq(
      field_string(as_object(parse_json(created.body)), "session"),
      "picked",
    )
    let override = request_ok(
      port,
      "GET",
      "/api/sessions/picked/provider",
      token,
      None,
      None,
    )
    assert_eq(override.status, 200, msg=override.body)
    assert_eq(
      field_string(as_object(parse_json(override.body)), "provider"),
      "p1",
    )

    // A plain session has no override (and the default applies).
    let plain = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"plain\",\"session\":\"plain\"}"),
    )
    assert_eq(plain.status, 201, msg=plain.body)
    let plain_override = request_ok(
      port,
      "GET",
      "/api/sessions/plain/provider",
      token,
      None,
      None,
    )
    assert_eq(plain_override.status, 200, msg=plain_override.body)
    match as_object(parse_json(plain_override.body)).get("provider") {
      Some(@json.Json::Null) => ()
      _ =>
        fail(
          "a plain session must have no provider override: " +
          plain_override.body,
        )
    }

    // Unknown, disabled and blank providers are refused before any session starts.
    let unknown = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"x\",\"provider\":\"nope\"}"),
    )
    assert_eq(unknown.status, 404, msg=unknown.body)
    let off = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"x\",\"provider\":\"p2\"}"),
    )
    assert_eq(off.status, 409, msg=off.body)
    assert_true(
      field_string(as_object(parse_json(off.body)), "error").contains(
        "disabled",
      ),
    )
    let blank = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some("{\"task\":\"x\",\"provider\":\"  \"}"),
    )
    assert_eq(blank.status, 400, msg=blank.body)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}
