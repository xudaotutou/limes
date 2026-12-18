// Cross-reader parity: the MoonBit half of `crates/session/tests/parity.rs`.
//
// A session directory has two readers — this package (the console API and the browser
// timeline) and the Rust `limes-session` crate (the terminal door) — and they must derive the
// same record. The corpus under `tests/fixtures/sessions/` is the shared contract: every case
// is a session directory, every case has one golden JSON document under `expected/`, and both
// readers assert they reproduce it. When both match one golden file they match each other,
// without either side calling the other.
//
// Regenerate the goldens after an intentional change to the record (never to make a red test
// green without deciding which reader is right):
//
// ```sh
// UPDATE_GOLDEN=1 cargo test -p limes-session --test parity
// ```
//
// `moon test` runs with the module root (`console/`) as the working directory, so the corpus
// is one level up. The dump shape is test-only: it names the public API's fields exactly, so a
// diff points at the field that drifted.

///|
const CORPUS : String = "../tests/fixtures/sessions"

///|
fn parity_json_option(value : String?) -> @json.Json {
  match value {
    Some(text) => @json.Json::string(text)
    None => @json.Json::null()
  }
}

///|
fn parity_json_count(value : Double) -> @json.Json {
  @json.Json::number(value)
}

///|
fn parity_meta(meta : @session.Meta) -> @json.Json {
  let fields : Array[(String, @json.Json)] = [
    ("session", @json.Json::string(meta.session)),
    ("task", @json.Json::string(meta.task)),
    ("turns", parity_json_count(meta.turns.to_double())),
    ("in_tokens", parity_json_count(meta.in_tokens.to_double())),
    ("out_tokens", parity_json_count(meta.out_tokens.to_double())),
    ("cached_tokens", parity_json_count(meta.cached_tokens.to_double())),
    ("cost_usd", parity_json_count(meta.cost_usd)),
    ("status", @json.Json::string(meta.status)),
    ("started", @json.Json::string(meta.started)),
    ("finished", parity_json_option(meta.finished)),
    ("summary", parity_json_option(meta.summary)),
    ("harness", parity_json_option(meta.harness)),
    ("component_sha256", parity_json_option(meta.component_sha256)),
  ]
  @json.Json::object(Map(fields))
}

///|
fn parity_task(task : @session.Task) -> @json.Json {
  let fields : Array[(String, @json.Json)] = [
    ("id", parity_json_count(task.id.to_double())),
    ("kind", @json.Json::string(task.kind)),
    ("harness", parity_json_option(task.harness)),
    ("at", @json.Json::string(task.at)),
    ("state", @json.Json::string(task.state)),
    ("output", parity_json_option(task.output)),
  ]
  @json.Json::object(Map(fields))
}

///|
fn parity_event(event : @session.Event) -> @json.Json {
  let fields : Array[(String, @json.Json)] = [
    ("seq", parity_json_count(event.seq.to_double())),
    ("kind", @json.Json::string(event.kind.as_str())),
    ("detail", @json.Json::string(event.detail)),
    ("at", parity_json_option(event.at)),
  ]
  @json.Json::object(Map(fields))
}

///|
fn parity_dump(session : @session.Session) -> @json.Json {
  let tasks : Array[@json.Json] = []
  for task in session.tasks() {
    tasks.push(parity_task(task))
  }
  let timeline : Array[@json.Json] = []
  for event in session.timeline(None) {
    timeline.push(parity_event(event))
  }
  let fields : Array[(String, @json.Json)] = [
    ("id", @json.Json::string(session.id())),
    ("meta", parity_meta(session.meta())),
    ("running", @json.Json::boolean(session.is_running())),
    ("tasks", @json.Json::array(tasks)),
    ("timeline", @json.Json::array(timeline)),
  ]
  @json.Json::object(Map(fields))
}

///|
test "the MoonBit reader matches the shared session corpus" {
  let entries = @fs.read_dir(CORPUS) catch {
    _ => fail("cannot read the session corpus at \{CORPUS}")
  }
  let mut cases = 0
  for entry in entries {
    let name = entry
    if name == "expected" {
      continue
    }
    let dir = CORPUS + "/" + name
    if !(@fs.is_dir(dir) catch { _ => false }) {
      continue
    }
    cases = cases + 1
    let session = match @session.Session::open(dir) {
      Ok(session) => session
      Err(message) => fail("opening corpus session \{name}: \{message}")
    }
    let golden_path = CORPUS + "/expected/" + name + ".json"
    let golden_text = @fs.read_file_to_string(golden_path) catch {
      _ => fail("missing golden \{golden_path}; regenerate the corpus goldens")
    }
    let expected = @json.parse(golden_text) catch {
      _ => fail("cannot parse the golden \{golden_path}")
    }
    let actual = parity_dump(session)
    if actual != expected {
      fail(
        "the MoonBit reader drifted from the shared corpus for \{name}:\n  expected: \{expected.stringify(indent=2)}\n  actual:   \{actual.stringify(indent=2)}",
      )
    }
  }
  if cases < 5 {
    fail("expected at least five corpus cases, found \{cases}")
  }
}
