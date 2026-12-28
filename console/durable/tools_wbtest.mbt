///|
/// Whitebox tests for `tools.mbt` (ADR 0033 Phase 1; durable owner from ADR 0037
/// Phase 2): manifest validation, permission emptiness (including the full forge-style
/// empty grammar), path/symlink/digest/size checks, candidate/active materialization and
/// modes, candidate artifact readback and full active-directory sync (wave 6).

///|
fn tw_check(cond : Bool, message : String) -> Unit raise {
  if !cond {
    fail(message)
  }
}

///|
/// The permission bits of `path` as `stat -c %a` prints them ("644"). The durable
/// filesystem packages expose no mode getter, so the tests ask the system; test tooling
/// only (Linux/CI), never production code.
#cfg(not(platform="windows"))
async fn tw_file_mode(path : String) -> String {
  let result = @process.run(
    "stat",
    ["-c", "%a", path],
    inherit_env=true,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    error => fail("could not stat " + path + ": " + error.to_string())
  }
  if result.exit_code != 0 {
    fail(
      "stat failed for " +
      path +
      ": " +
      @utf8.decode_lossy(result.stderr_binary()),
    )
  }
  @utf8.decode_lossy(result.stdout_binary()).trim().to_owned()
}

///|
#cfg(platform="windows")
fn tw_assert_mode(_path : String, _expected : String) -> Unit {
  // Keep the test-only process dependency used on Windows, where the stat helper is absent.
  ignore(@process.hard_cancel())
}

///|
#cfg(not(platform="windows"))
async fn tw_assert_mode(path : String, expected : String) -> Unit {
  assert_eq(tw_file_mode(path), expected)
}

///|
async fn tw_exists(path : String) -> Bool {
  @afs.exists(path) catch {
    _ => false
  }
}

///|
async fn tw_mkdir(path : String) -> Unit {
  @afs.mkdir(path, recursive=true) catch {
    error => fail("could not create " + path + ": " + error.to_string())
  }
}

///|
fn tw_empty_forge_permissions() -> @json.Json {
  @json.Json::object({
    "fs": @json.Json::object({
      "read": @json.Json::array([]),
      "write": @json.Json::array([]),
    }),
    "net": @json.Json::object({
      "dns": @json.Json::array([]),
      "connect": @json.Json::array([]),
      "bind": @json.Json::array([]),
    }),
    "env": @json.Json::object({
      "from_host": @json.Json::array([]),
      "required_from_host": @json.Json::array([]),
      "set": @json.Json::object(Map([])),
    }),
    "process": @json.Json::object({ "spawn": @json.Json::boolean(false) }),
  })
}

///|
fn tw_wasm_v1() -> Bytes {
  @utf8.encode("test-wasm-bytes-v1")
}

///|
fn tw_wasm_v2() -> Bytes {
  @utf8.encode("test-wasm-bytes-v2")
}

///|
fn tw_manifest_value(
  name : String,
  version : String,
  permissions : @json.Json,
  wasm : Bytes,
) -> @json.Json {
  @json.Json::object({
    "schemaVersion": @json.Json::number(1.0),
    "name": @json.Json::string(name),
    "version": @json.Json::string(version),
    "description": @json.Json::string("A test tool"),
    "entry": @json.Json::string("tool.wasm"),
    "runtime": @json.Json::string("moonrun-v1"),
    "inputSchema": @json.Json::object({ "type": @json.Json::string("object") }),
    "permissions": permissions,
    "sourceSha256": @json.Json::string("1".repeat(64)),
    "wasmSha256": @json.Json::string(sha256_hex(wasm)),
  })
}

///|
fn tw_manifest_text(
  name : String,
  version : String,
  permissions : @json.Json,
  wasm : Bytes,
) -> String {
  tw_manifest_value(name, version, permissions, wasm).stringify()
}

///|
fn tw_map_set(
  base : Map[String, @json.Json],
  key : String,
  value : @json.Json,
) -> @json.Json {
  let copy : Map[String, @json.Json] = Map([])
  for k, v in base {
    copy.set(k, v)
  }
  copy.set(key, value)
  @json.Json::object(copy)
}

///|
fn tw_map_without(base : Map[String, @json.Json], key : String) -> @json.Json {
  let copy : Map[String, @json.Json] = Map([])
  for k, v in base {
    if k != key {
      copy.set(k, v)
    }
  }
  @json.Json::object(copy)
}

///|
/// Put a manifest and its wasm in the session's ephemeral work copy under `dist/`.
fn tw_stage(
  home : String,
  session : String,
  manifest_text : String,
  wasm : Bytes,
  entry : String,
) -> Unit {
  let dist = "ephemeral/" + session + "/work/dist/"
  write_fixture(home, dist + "tool.manifest.json", manifest_text)
  write_fixture_bytes(home, dist + entry, wasm)
}

///|
/// Stage, validate and store one candidate through the public proposal/candidate pipeline.
async fn tw_store_candidate(
  home : String,
  tool_id : String,
  name : String,
  version : String,
  permissions : @json.Json,
  wasm : Bytes,
) -> Unit {
  let session = "s-" + tool_id
  let manifest_text = tw_manifest_text(name, version, permissions, wasm)
  tw_stage(home, session, manifest_text, wasm, "tool.wasm")
  let artifact = match
    read_tool_proposal(home, session, "dist/tool.manifest.json") {
    Ok(value) => value
    Err(error) => abort("proposal for " + name + " rejected: " + error)
  }
  match store_tool_candidate(home, tool_id, artifact) {
    Ok(_) => ()
    Err(error) => abort("storing candidate " + tool_id + " failed: " + error)
  }
}

///|
/// Create a fixture symlink (POSIX only; tests are skipped on Windows).
#cfg(not(platform="windows"))
async fn tw_symlink(target : String, link : String) -> Unit {
  @afs.symlink(target~, link) catch {
    error =>
      abort("could not create symlink " + link + ": " + error.to_string())
  }
}

///|
/// List a directory's entry names in UTF-8 byte order. MoonBit's default `String` ordering
/// is shortlex (length first), so `list_dir_sorted` would put "beta" before "alpha".
fn tw_byte_sorted_dir(path : String) -> Array[String] {
  let names = list_dir_sorted(path)
  let sorted : Array[String] = []
  for name in names {
    sorted.push(name)
  }
  sorted.sort_by((left, right) => utf8_byte_compare(left, right))
  sorted
}

///|
test "tools: permissions_empty accepts the full forge empty grammar and rejects non-empty/unknown keys" {
  let empty = [
    @json.Json::object(Map([])),
    @json.Json::object({ "fs": @json.Json::object(Map([])) }),
    tw_empty_forge_permissions(),
  ]
  for permissions in empty {
    tw_check(
      permissions_empty(permissions),
      "empty permissions: " + permissions.stringify(),
    )
  }
  let non_empty = [
    // `env.read` is not part of the full manifest grammar: an unknown subkey is non-empty.
    @json.Json::object({
      "env": @json.Json::object({ "read": @json.Json::array([]) }),
    }),
    // Full forge shape with one non-empty capability.
    @json.Json::object({
      "fs": @json.Json::object({
        "read": @json.Json::array([@json.Json::string("src/**")]),
        "write": @json.Json::array([]),
      }),
      "net": @json.Json::object({
        "dns": @json.Json::array([]),
        "connect": @json.Json::array([]),
        "bind": @json.Json::array([]),
      }),
      "env": @json.Json::object({
        "from_host": @json.Json::array([]),
        "required_from_host": @json.Json::array([]),
        "set": @json.Json::object(Map([])),
      }),
      "process": @json.Json::object({ "spawn": @json.Json::boolean(false) }),
    }),
    @json.Json::object({
      "net": @json.Json::object({
        "dns": @json.Json::array([@json.Json::string("example.com")]),
      }),
    }),
    @json.Json::object({
      "net": @json.Json::object({
        "bind": @json.Json::array([@json.Json::string("127.0.0.1:0")]),
      }),
    }),
    @json.Json::object({
      "env": @json.Json::object({
        "set": @json.Json::object({ "X": @json.Json::string("1") }),
      }),
    }),
    @json.Json::object({
      "env": @json.Json::object({
        "from_host": @json.Json::array([@json.Json::string("HOME")]),
      }),
    }),
    @json.Json::object({
      "env": @json.Json::object({
        "required_from_host": @json.Json::array([@json.Json::string("HOME")]),
      }),
    }),
    @json.Json::object({
      "net": @json.Json::object({
        "connect": @json.Json::array([@json.Json::string("example.com:443")]),
      }),
    }),
    @json.Json::object({
      "process": @json.Json::object({ "spawn": @json.Json::boolean(true) }),
    }),
    // Unknown subkeys/values are non-empty and need an operator grant.
    @json.Json::object({
      "fs": @json.Json::object({
        "read": @json.Json::array([]),
        "extra": @json.Json::array([]),
      }),
    }),
    @json.Json::object({
      "net": @json.Json::object({ "connect": @json.Json::string("all") }),
    }),
    @json.Json::object({
      "process": @json.Json::object({ "spawn": @json.Json::string("yes") }),
    }),
    @json.Json::object({ "exec": @json.Json::object(Map([])) }),
    @json.Json::object({
      "env": @json.Json::object({ "set": @json.Json::array([]) }),
    }),
    @json.Json::object({
      "fs": @json.Json::object({
        "read": @json.Json::array([]),
        "write": @json.Json::null(),
      }),
    }),
  ]
  for permissions in non_empty {
    tw_check(
      !permissions_empty(permissions),
      "non-empty permissions: " + permissions.stringify(),
    )
  }
}

///|
test "tools: canonical JSON and manifest schema validation" {
  let wasm = tw_wasm_v1()
  let permissions = @json.Json::object({
    "process": @json.Json::object({ "spawn": @json.Json::boolean(false) }),
    "net": @json.Json::object({ "connect": @json.Json::array([]) }),
    "fs": @json.Json::object({
      "write": @json.Json::array([]),
      "read": @json.Json::array([]),
    }),
    "env": @json.Json::object({ "read": @json.Json::array([]) }),
  })
  assert_eq(
    canonical_tool_json(permissions),
    "{\"env\":{\"read\":[]},\"fs\":{\"read\":[],\"write\":[]},\"net\":{\"connect\":[]},\"process\":{\"spawn\":false}}",
  )
  assert_eq(canonical_tool_json(@json.Json::object(Map([]))), "{}")
  let valid = tw_manifest_text(
    "demo",
    "1.0.0",
    tw_empty_forge_permissions(),
    wasm,
  )
  let parsed = match parse_tool_manifest(valid) {
    Ok(value) => value
    Err(error) => fail("valid manifest rejected: " + error)
  }
  assert_eq(parsed.name, "demo")
  assert_eq(parsed.version, "1.0.0")
  assert_eq(parsed.entry, "tool.wasm")
  assert_eq(parsed.runtime, "moonrun-v1")
  assert_eq(parsed.wasm_sha256, sha256_hex(wasm))
  // The full forge empty permission grammar parses and is empty.
  tw_check(permissions_empty(parsed.permissions), "forge empty permissions")

  let base_map = match
    tw_manifest_value("demo", "1.0.0", tw_empty_forge_permissions(), wasm) {
    @json.Json::Object(map) => map
    _ => abort("base")
  }
  let with_value = fn(key : String, value : @json.Json) -> @json.Json {
    tw_map_set(base_map, key, value)
  }
  let bad_cases : Array[(String, @json.Json)] = [
    ("unknown field", with_value("extra", @json.Json::string("x"))),
    ("missing field", tw_map_without(base_map, "description")),
    ("schema", with_value("schemaVersion", @json.Json::number(2.0))),
    ("name uppercase", with_value("name", @json.Json::string("Demo"))),
    ("name leading digit", with_value("name", @json.Json::string("1demo"))),
    ("version empty", with_value("version", @json.Json::string(""))),
    ("version long", with_value("version", @json.Json::string("v".repeat(65)))),
    (
      "description long",
      with_value("description", @json.Json::string("d".repeat(4097))),
    ),
    ("runtime", with_value("runtime", @json.Json::string("wasmtime-v1"))),
    ("inputSchema", with_value("inputSchema", @json.Json::string("object"))),
    ("permissions array", with_value("permissions", @json.Json::array([]))),
    (
      "permissions unknown key",
      with_value(
        "permissions",
        @json.Json::object({ "exec": @json.Json::object(Map([])) }),
      ),
    ),
    (
      "permissions non-object value",
      with_value(
        "permissions",
        @json.Json::object({ "fs": @json.Json::array([]) }),
      ),
    ),
    ("sourceSha", with_value("sourceSha256", @json.Json::string("ABC"))),
    ("wasmSha", with_value("wasmSha256", @json.Json::string("A".repeat(64)))),
    ("builder", with_value("builder", @json.Json::string("x"))),
  ]
  for
    entry in [
      "../tool.wasm", "sub/tool.wasm", "sub\\tool.wasm", "tool.exe", "tool.wasm.bak",
      "",
    ] {
    // (collected below so the array can stay a single literal type)
    let _ = entry
  }
  let bad = bad_cases
  for
    entry in [
      "../tool.wasm", "sub/tool.wasm", "sub\\tool.wasm", "tool.exe", "tool.wasm.bak",
      "",
    ] {
    bad.push(("entry " + entry, with_value("entry", @json.Json::string(entry))))
  }
  for (label, value) in bad {
    match parse_tool_manifest(value.stringify()) {
      Ok(_) =>
        fail(
          "manifest should be rejected (" + label + "): " + value.stringify(),
        )
      Err(error) => tw_check(error.length() > 0, "error for " + label)
    }
  }
  tw_check(parse_tool_manifest("not json") is Err(_), "malformed JSON rejected")
  tw_check(parse_tool_manifest("[]") is Err(_), "non-object manifest rejected")
  tw_check(
    parse_tool_manifest("{\"a\":\"" + "x".repeat(262200) + "\"}") is Err(_),
    "oversize manifest rejected by the pure parser",
  )
  // The full forge empty object is NOT rejected for its known extra subkeys.
  let forge_manifest = tw_manifest_text(
    "forge_tool",
    "0.1.0",
    tw_empty_forge_permissions(),
    wasm,
  )
  tw_check(
    parse_tool_manifest(forge_manifest) is Ok(_),
    "forge empty manifest accepted",
  )
}

///|
test "tools: valid names and plain .wasm entries" {
  for name in ["a", "demo", "my_tool-1.0", "a".repeat(64)] {
    tw_check(valid_tool_name(name), "valid name " + name)
  }
  for name in ["", "Demo", "1demo", "_demo", "a/b", "a b", "a".repeat(65)] {
    tw_check(!valid_tool_name(name), "invalid name " + debug_quote(name))
  }
  for entry in ["tool.wasm", "a.b.wasm", "x.wasm"] {
    tw_check(valid_tool_entry(entry), "valid entry " + entry)
  }
  for
    entry in [
      "tool", ".wasm", "a/b.wasm", "..\\a.wasm", "tool.wasm/", "a..wasm", "tool.WASM",
    ] {
    tw_check(!valid_tool_entry(entry), "invalid entry " + debug_quote(entry))
  }
}

///|
// Windows skip: creating the fixture symlinks requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "tools: read_tool_proposal validates paths, symlinks, sizes and digests" {
  let home = fixture_root("tools-read")
  defer cleanup_tree(home)
  let session = "s-proposer"
  let wasm = tw_wasm_v1()
  let permissions = tw_empty_forge_permissions()
  let manifest_text = tw_manifest_text("demo", "1.0.0", permissions, wasm)
  tw_stage(home, session, manifest_text, wasm, "tool.wasm")
  let artifact = match
    read_tool_proposal(home, session, "dist/tool.manifest.json") {
    Ok(value) => value
    Err(error) => fail("valid proposal rejected: " + error)
  }
  assert_eq(artifact.manifest.name, "demo")
  assert_eq(artifact.wasm_sha256, sha256_hex(wasm))
  assert_eq(artifact.manifest_sha256, sha256_hex(@utf8.encode(manifest_text)))
  tw_check(
    artifact.permissions_empty,
    "forge empty permissions are pure compute",
  )
  assert_eq(
    artifact.requested_permissions_json,
    canonical_tool_json(permissions),
  )

  // Missing workdir and missing manifest.
  let no_work = match
    read_tool_proposal(home, "s-missing", "dist/tool.manifest.json") {
    Ok(_) => fail("missing workdir must fail")
    Err(error) => error
  }
  tw_check(
    no_work.contains("working copy"),
    "missing workdir error: " + no_work,
  )
  let no_file = match read_tool_proposal(home, session, "dist/nope.json") {
    Ok(_) => fail("missing manifest must fail")
    Err(error) => error
  }
  tw_check(
    no_file.contains("does not exist"),
    "missing manifest error: " + no_file,
  )
  for
    path in [
      "/etc/passwd", "../outside.json", "dist/../../x.json", "dist\\tool.manifest.json",
      "",
    ] {
    let error = match read_tool_proposal(home, session, path) {
      Ok(_) => fail("bad path accepted: " + debug_quote(path))
      Err(error) => error
    }
    tw_check(
      error.contains("invalid manifest path"),
      "bad path error: " + error,
    )
  }
  // Manifest symlink and symlinked directory component are refused.
  let work = join_path(join_path(join_path(home, "ephemeral"), session), "work")
  let link = join_path(work, "dist/link.json")
  @afs.symlink(target=join_path(work, "dist/tool.manifest.json"), link) catch {
    _ => ()
  }
  let link_error = match read_tool_proposal(home, session, "dist/link.json") {
    Ok(_) => fail("manifest symlink must be refused")
    Err(error) => error
  }
  tw_check(
    link_error.contains("regular file") || link_error.contains("symlink"),
    "symlink manifest error: " + link_error,
  )
  let dir_link = join_path(work, "linked")
  @afs.symlink(target=join_path(work, "dist"), dir_link) catch {
    _ => ()
  }
  let dir_error = match
    read_tool_proposal(home, session, "linked/tool.manifest.json") {
    Ok(_) => fail("symlinked directory must be refused")
    Err(error) => error
  }
  tw_check(
    dir_error.contains("real directory"),
    "symlinked dir error: " + dir_error,
  )

  // WASM digest mismatch.
  let base_map = match tw_manifest_value("demo", "1.0.0", permissions, wasm) {
    @json.Json::Object(map) => map
    _ => abort("base")
  }
  let mutated = tw_map_set(
    base_map,
    "wasmSha256",
    @json.Json::string("0".repeat(64)),
  )
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/badsha.manifest.json",
    mutated.stringify(),
  )
  let sha_error = match
    read_tool_proposal(home, session, "dist/badsha.manifest.json") {
    Ok(_) => fail("digest mismatch must fail")
    Err(error) => error
  }
  tw_check(
    sha_error.contains("does not match wasmSha256"),
    "digest error: " + sha_error,
  )

  // Missing entry and empty wasm.
  let missing_entry_manifest = tw_map_set(
    base_map,
    "entry",
    @json.Json::string("missing.wasm"),
  )
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/noentry.manifest.json",
    missing_entry_manifest.stringify(),
  )
  let entry_error = match
    read_tool_proposal(home, session, "dist/noentry.manifest.json") {
    Ok(_) => fail("missing entry must fail")
    Err(error) => error
  }
  tw_check(
    entry_error.contains("does not exist"),
    "missing entry error: " + entry_error,
  )
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/empty.manifest.json",
    tw_manifest_text("demo", "2.0.0", permissions, b""),
  )
  write_fixture_bytes(
    home,
    "ephemeral/" + session + "/work/dist/tool.wasm",
    b"",
  )
  let empty_error = match
    read_tool_proposal(home, session, "dist/empty.manifest.json") {
    Ok(_) => fail("empty wasm must fail")
    Err(error) => error
  }
  tw_check(empty_error.contains("is empty"), "empty wasm error: " + empty_error)
  write_fixture_bytes(
    home,
    "ephemeral/" + session + "/work/dist/tool.wasm",
    wasm,
  )

  // Oversize manifest (262145+ bytes) and oversize wasm (32 MiB + 1).
  let big_manifest = "{\"a\":\"" + "x".repeat(262200) + "\"}"
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/big.manifest.json",
    big_manifest,
  )
  let big_error = match
    read_tool_proposal(home, session, "dist/big.manifest.json") {
    Ok(_) => fail("oversize manifest must fail")
    Err(error) => error
  }
  tw_check(
    big_error.contains("too large"),
    "oversize manifest error: " + big_error,
  )
  let huge_wasm = @utf8.encode("z".repeat(33554433))
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/huge.manifest.json",
    tw_manifest_text("demo", "2.0.0", permissions, wasm),
  )
  write_fixture_bytes(
    home,
    "ephemeral/" + session + "/work/dist/tool.wasm",
    huge_wasm,
  )
  let huge_error = match
    read_tool_proposal(home, session, "dist/huge.manifest.json") {
    Ok(_) => fail("oversize wasm must fail")
    Err(error) => error
  }
  tw_check(
    huge_error.contains("too large"),
    "oversize wasm error: " + huge_error,
  )
}

///|
async test "tools: candidate store and atomic active materialization use 0755/0644" {
  let home = fixture_root("tools-store")
  defer cleanup_tree(home)
  let session = "s-store"
  let wasm = tw_wasm_v1()
  let permissions = tw_empty_forge_permissions()
  let manifest_text = tw_manifest_text("storetool", "0.1.0", permissions, wasm)
  tw_stage(home, session, manifest_text, wasm, "tool.wasm")
  let artifact = match
    read_tool_proposal(home, session, "dist/tool.manifest.json") {
    Ok(value) => value
    Err(error) => fail("proposal: " + error)
  }
  let tool_id = "tl_" + "a".repeat(24)
  match store_tool_candidate(home, tool_id, artifact) {
    Ok(_) => ()
    Err(error) => fail("store candidate failed: " + error)
  }
  let candidate = tool_candidate_dir(home, tool_id)
  tw_check(
    tw_exists(join_path(candidate, "tool.manifest.json")),
    "candidate manifest",
  )
  tw_check(tw_exists(join_path(candidate, "tool.wasm")), "candidate wasm")
  tw_assert_mode(candidate, "755")
  tw_assert_mode(join_path(candidate, "tool.manifest.json"), "644")
  tw_assert_mode(join_path(candidate, "tool.wasm"), "644")
  assert_eq(
    @afs.read_text(join_path(candidate, "tool.manifest.json")) catch {
      _ => ""
    },
    manifest_text,
  )
  let conflict = match store_tool_candidate(home, tool_id, artifact) {
    Ok(_) => fail("duplicate candidate must fail")
    Err(error) => error
  }
  tw_check(
    conflict.contains("already exists"),
    "candidate conflict: " + conflict,
  )
  let bad_id = match store_tool_candidate(home, "nope", artifact) {
    Ok(_) => fail("bad id must fail")
    Err(error) => error
  }
  tw_check(bad_id.contains("invalid tool id"), "bad id error: " + bad_id)

  match materialize_active_tool(home, "storetool", artifact) {
    Ok(_) => ()
    Err(error) => fail("materialize failed: " + error)
  }
  let active = tool_active_dir(home, "storetool")
  tw_check(
    tw_exists(join_path(active, "tool.manifest.json")),
    "active manifest",
  )
  tw_check(tw_exists(join_path(active, "tool.wasm")), "active wasm")
  tw_assert_mode(active, "755")
  tw_assert_mode(join_path(active, "tool.manifest.json"), "644")
  tw_assert_mode(join_path(active, "tool.wasm"), "644")

  // Replace with a new artifact: content changes; no temp/old dirs remain.
  let wasm2 = tw_wasm_v2()
  let manifest2 = tw_manifest_text("storetool", "0.2.0", permissions, wasm2)
  write_fixture(
    home,
    "ephemeral/" + session + "/work/dist/tool.manifest.json",
    manifest2,
  )
  write_fixture_bytes(
    home,
    "ephemeral/" + session + "/work/dist/tool.wasm",
    wasm2,
  )
  let artifact2 = match
    read_tool_proposal(home, session, "dist/tool.manifest.json") {
    Ok(value) => value
    Err(error) => fail("proposal 2: " + error)
  }
  match materialize_active_tool(home, "storetool", artifact2) {
    Ok(_) => ()
    Err(error) => fail("replace failed: " + error)
  }
  assert_eq(
    @afs.read_text(join_path(active, "tool.manifest.json")) catch {
      _ => ""
    },
    manifest2,
  )
  let entries = @afs.readdir(
    join_path(join_path(home, "tools"), "active"),
    sort=true,
  ) catch {
    _ => []
  }
  assert_eq(entries.length(), 1)
  assert_eq(entries[0], "storetool")

  match remove_active_tool(home, "storetool") {
    Ok(_) => ()
    Err(error) => fail("remove active failed: " + error)
  }
  tw_check(!tw_exists(active), "active removed")
  match remove_active_tool(home, "storetool") {
    Ok(_) => ()
    Err(error) =>
      fail("removing a missing active tool should be fine: " + error)
  }
  match remove_tool_candidate(home, tool_id) {
    Ok(_) => ()
    Err(error) => fail("remove candidate failed: " + error)
  }
  tw_check(!tw_exists(candidate), "candidate removed")
}

///|
async test "tools: tools_active_nonempty ignores missing/hidden entries and sees active tools" {
  let home = fixture_root("tools-active-check")
  defer cleanup_tree(home)
  tw_check(!tools_active_nonempty(home), "no tools/active yet -> false")
  let active_root = join_path(join_path(home, "tools"), "active")
  tw_mkdir(active_root)
  tw_check(!tools_active_nonempty(home), "empty tools/active -> false")
  // Atomic materialization staging siblings are hidden and must not count as active tools.
  tw_mkdir(join_path(active_root, ".tmp-tool-123"))
  tw_check(
    !tools_active_nonempty(home),
    "hidden .tmp-* staging dirs do not count",
  )
  // The managed toolhost's durable state dir is a sibling of active/, not an active tool:
  // it alone never triggers the lazy toolhost start rule.
  tw_mkdir(join_path(join_path(home, "tools"), "state"))
  tw_check(
    !tools_active_nonempty(home),
    "tools/state sibling does not count as an active tool",
  )
  tw_mkdir(join_path(active_root, "real-tool"))
  tw_check(tools_active_nonempty(home), "a materialized active tool -> true")
}

///|
async test "tools: read_tool_candidate_artifact returns a validated artifact and rejects corrupt or missing candidates" {
  let home = fixture_root("tools-candidate-read")
  defer cleanup_tree(home)
  let permissions = tw_empty_forge_permissions()
  let wasm = tw_wasm_v1()
  let id = "tl_" + "1".repeat(24)
  tw_store_candidate(home, id, "demo", "1.0.0", permissions, wasm)
  let manifest_text = tw_manifest_text("demo", "1.0.0", permissions, wasm)
  let artifact = match read_tool_candidate_artifact(home, id) {
    Ok(value) => value
    Err(error) => fail("valid candidate rejected: " + error)
  }
  assert_eq(artifact.manifest.name, "demo")
  assert_eq(artifact.manifest.version, "1.0.0")
  assert_eq(artifact.manifest.entry, "tool.wasm")
  assert_eq(artifact.manifest_text, manifest_text)
  tw_check(
    artifact.manifest_bytes == @utf8.encode(manifest_text),
    "candidate manifest bytes round-trip",
  )
  assert_eq(artifact.manifest_sha256, sha256_hex(@utf8.encode(manifest_text)))
  tw_check(artifact.wasm_bytes == wasm, "candidate wasm bytes round-trip")
  assert_eq(artifact.wasm_sha256, sha256_hex(wasm))
  assert_eq(
    artifact.requested_permissions_json,
    canonical_tool_json(permissions),
  )
  tw_check(artifact.permissions_empty, "candidate permissions are empty")

  // Invalid ids are refused before any candidate directory is inspected.
  for
    bad_id in [
      "nope",
      "tl_",
      "tl_" + "A".repeat(24),
      "tl_" + "a".repeat(23),
      "tl_" + "a".repeat(25),
      "tl_" + "a".repeat(23) + "/",
      "../tl_" + "a".repeat(24),
    ] {
    let error = match read_tool_candidate_artifact(home, bad_id) {
      Ok(_) => fail("invalid tool id accepted: " + debug_quote(bad_id))
      Err(error) => error
    }
    tw_check(error.contains("invalid tool id"), "invalid id error: " + error)
  }

  // A home with no tools directory has no candidates; nothing is created.
  let fresh = fixture_root("tools-candidate-fresh")
  defer cleanup_tree(fresh)
  let no_root = match read_tool_candidate_artifact(fresh, id) {
    Ok(_) => fail("missing candidates root must fail")
    Err(error) => error
  }
  tw_check(
    no_root.contains("does not exist") && no_root.contains("candidates"),
    "missing candidates root error: " + no_root,
  )
  tw_check(
    !tw_exists(join_path(fresh, "tools")),
    "candidate read creates no tools directory",
  )

  // A regular file where the candidates root or a candidate directory belongs is refused.
  let file_root_home = join_path(home, "file-candidates-root")
  write_fixture(file_root_home, "tools/candidates", "not a directory")
  let file_root_error = match read_tool_candidate_artifact(file_root_home, id) {
    Ok(_) => fail("file candidates root must be refused")
    Err(error) => error
  }
  tw_check(
    file_root_error.contains("candidates") &&
    file_root_error.contains("real directory"),
    "file candidates root error: " + file_root_error,
  )
  let file_candidate_home = join_path(home, "file-candidate-dir")
  write_fixture(
    file_candidate_home,
    "tools/candidates/" + id,
    "not a directory",
  )
  let file_candidate_error = match
    read_tool_candidate_artifact(file_candidate_home, id) {
    Ok(_) => fail("file candidate directory must be refused")
    Err(error) => error
  }
  tw_check(
    file_candidate_error.contains("tool candidate") &&
    file_candidate_error.contains("real directory"),
    "file candidate directory error: " + file_candidate_error,
  )

  // Missing candidate directory.
  let missing_id = "tl_" + "2".repeat(24)
  let missing_error = match read_tool_candidate_artifact(home, missing_id) {
    Ok(_) => fail("missing candidate must fail")
    Err(error) => error
  }
  tw_check(
    missing_error.contains("does not exist") &&
    missing_error.contains("tool candidate"),
    "missing candidate error: " + missing_error,
  )

  // Missing manifest: store a valid candidate, then remove its manifest.
  let no_manifest_id = "tl_" + "3".repeat(24)
  tw_store_candidate(
    home, no_manifest_id, "nomanifest", "1.0.0", permissions, wasm,
  )
  @afs.remove(
    join_path(tool_candidate_dir(home, no_manifest_id), tool_manifest_filename),
  ) catch {
    error => fail("could not remove fixture manifest: " + error.to_string())
  }
  let manifest_error = match
    read_tool_candidate_artifact(home, no_manifest_id) {
    Ok(_) => fail("missing manifest must fail")
    Err(error) => error
  }
  tw_check(
    manifest_error.contains("does not exist") &&
    manifest_error.contains("manifest"),
    "missing manifest error: " + manifest_error,
  )

  // Missing wasm entry named by the manifest.
  let no_entry_id = "tl_" + "4".repeat(24)
  tw_store_candidate(home, no_entry_id, "noentry", "1.0.0", permissions, wasm)
  @afs.remove(join_path(tool_candidate_dir(home, no_entry_id), "tool.wasm")) catch {
    error => fail("could not remove fixture wasm: " + error.to_string())
  }
  let entry_error = match read_tool_candidate_artifact(home, no_entry_id) {
    Ok(_) => fail("missing wasm entry must fail")
    Err(error) => error
  }
  tw_check(
    entry_error.contains("does not exist") &&
    entry_error.contains("candidate tool wasm"),
    "missing entry error: " + entry_error,
  )

  // Corrupted wasm: the bytes no longer hash to the manifest's wasmSha256.
  let corrupt_id = "tl_" + "5".repeat(24)
  tw_store_candidate(home, corrupt_id, "corrupt", "1.0.0", permissions, wasm)
  write_fixture_bytes(
    home,
    "tools/candidates/" + corrupt_id + "/tool.wasm",
    tw_wasm_v2(),
  )
  let digest_error = match read_tool_candidate_artifact(home, corrupt_id) {
    Ok(_) => fail("corrupted wasm must fail")
    Err(error) => error
  }
  tw_check(
    digest_error.contains("candidate wasm sha256 does not match the manifest"),
    "digest mismatch error: " + digest_error,
  )
  tw_check(
    digest_error.contains("expected " + sha256_hex(wasm)) &&
    digest_error.contains("got " + sha256_hex(tw_wasm_v2())),
    "digest mismatch facts: " + digest_error,
  )

  // Empty wasm entry.
  let empty_id = "tl_" + "6".repeat(24)
  tw_store_candidate(home, empty_id, "empty", "1.0.0", permissions, wasm)
  write_fixture_bytes(home, "tools/candidates/" + empty_id + "/tool.wasm", b"")
  let empty_error = match read_tool_candidate_artifact(home, empty_id) {
    Ok(_) => fail("empty wasm must fail")
    Err(error) => error
  }
  tw_check(
    empty_error.contains("candidate tool wasm") &&
    empty_error.contains("is empty"),
    "empty wasm error: " + empty_error,
  )

  // Invalid UTF-8 manifest and invalid manifest JSON.
  let utf8_id = "tl_" + "7".repeat(24)
  tw_store_candidate(home, utf8_id, "badutf8", "1.0.0", permissions, wasm)
  write_fixture_bytes(
    home,
    "tools/candidates/" + utf8_id + "/tool.manifest.json",
    b"\xff\xfe",
  )
  let utf8_error = match read_tool_candidate_artifact(home, utf8_id) {
    Ok(_) => fail("non-UTF-8 manifest must fail")
    Err(error) => error
  }
  tw_check(
    utf8_error.contains("candidate tool manifest is not valid UTF-8"),
    "non-UTF-8 manifest error: " + utf8_error,
  )
  let invalid_id = "tl_" + "8".repeat(24)
  tw_store_candidate(home, invalid_id, "badjson", "1.0.0", permissions, wasm)
  write_fixture(
    home,
    "tools/candidates/" + invalid_id + "/tool.manifest.json",
    "not json",
  )
  let json_error = match read_tool_candidate_artifact(home, invalid_id) {
    Ok(_) => fail("invalid manifest must fail")
    Err(error) => error
  }
  tw_check(
    json_error.contains("not valid JSON"),
    "invalid JSON error: " + json_error,
  )

  // An oversized candidate manifest is refused before parsing.
  let big_id = "tl_" + "9".repeat(24)
  write_fixture(
    home,
    "tools/candidates/" + big_id + "/tool.manifest.json",
    "{\"a\":\"" + "x".repeat(262200) + "\"}",
  )
  let big_error = match read_tool_candidate_artifact(home, big_id) {
    Ok(_) => fail("oversize candidate manifest must fail")
    Err(error) => error
  }
  tw_check(
    big_error.contains("candidate tool manifest is too large"),
    "oversize manifest error: " + big_error,
  )
}

///|
// Windows skip: creating the fixture symlinks requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "tools: candidate read and sync refuse symlinked roots, dirs, manifests and entries and unlink symlinked active entries" {
  let home = fixture_root("tools-symlink-safety")
  defer cleanup_tree(home)
  let permissions = tw_empty_forge_permissions()
  let wasm = tw_wasm_v1()
  let manifest_text = tw_manifest_text("demo", "1.0.0", permissions, wasm)
  let id = "tl_" + "a".repeat(24)

  // Case 1: the candidates root itself is a symlink to a valid candidate tree.
  let root_link_home = join_path(home, "root-link")
  tw_mkdir(join_path(root_link_home, "tools"))
  write_fixture(
    root_link_home,
    "alt/candidates/" + id + "/tool.manifest.json",
    manifest_text,
  )
  write_fixture_bytes(
    root_link_home,
    "alt/candidates/" + id + "/tool.wasm",
    wasm,
  )
  tw_symlink(
    join_path(join_path(root_link_home, "alt"), "candidates"),
    join_path(join_path(root_link_home, "tools"), "candidates"),
  )
  let root_link_error = match read_tool_candidate_artifact(root_link_home, id) {
    Ok(_) => fail("symlinked candidates root must be refused")
    Err(error) => error
  }
  tw_check(
    root_link_error.contains("candidates") &&
    (
      root_link_error.contains("real directory") ||
      root_link_error.contains("symlink")
    ),
    "symlinked candidates root error: " + root_link_error,
  )

  // Case 2: the candidate directory is a symlink to a valid candidate tree.
  let dir_link_home = join_path(home, "dir-link")
  tw_mkdir(join_path(dir_link_home, "tools/candidates"))
  write_fixture(
    dir_link_home,
    "alt/" + id + "/tool.manifest.json",
    manifest_text,
  )
  write_fixture_bytes(dir_link_home, "alt/" + id + "/tool.wasm", wasm)
  tw_symlink(
    join_path(join_path(dir_link_home, "alt"), id),
    join_path(join_path(dir_link_home, "tools/candidates"), id),
  )
  let dir_link_error = match read_tool_candidate_artifact(dir_link_home, id) {
    Ok(_) => fail("symlinked candidate dir must be refused")
    Err(error) => error
  }
  tw_check(
    dir_link_error.contains("tool candidate") &&
    (
      dir_link_error.contains("real directory") ||
      dir_link_error.contains("symlink")
    ),
    "symlinked candidate dir error: " + dir_link_error,
  )

  // Case 3: the manifest is a symlink to a valid manifest elsewhere.
  let manifest_link_home = join_path(home, "manifest-link")
  let manifest_link_dir = tool_candidate_dir(manifest_link_home, id)
  tw_mkdir(manifest_link_dir)
  write_fixture(manifest_link_home, "alt/manifest.json", manifest_text)
  write_fixture_bytes(
    manifest_link_home,
    "tools/candidates/" + id + "/tool.wasm",
    wasm,
  )
  tw_symlink(
    join_path(join_path(manifest_link_home, "alt"), "manifest.json"),
    join_path(manifest_link_dir, tool_manifest_filename),
  )
  let manifest_link_error = match
    read_tool_candidate_artifact(manifest_link_home, id) {
    Ok(_) => fail("symlinked candidate manifest must be refused")
    Err(error) => error
  }
  tw_check(
    manifest_link_error.contains("manifest") &&
    (
      manifest_link_error.contains("regular file") ||
      manifest_link_error.contains("symlink")
    ),
    "symlinked manifest error: " + manifest_link_error,
  )

  // Case 4: the wasm entry is a symlink to a valid wasm file elsewhere.
  let entry_link_home = join_path(home, "entry-link")
  let entry_link_dir = tool_candidate_dir(entry_link_home, id)
  tw_mkdir(entry_link_dir)
  write_fixture(
    entry_link_home,
    "tools/candidates/" + id + "/tool.manifest.json",
    manifest_text,
  )
  write_fixture_bytes(entry_link_home, "alt/tool.wasm", wasm)
  tw_symlink(
    join_path(join_path(entry_link_home, "alt"), "tool.wasm"),
    join_path(entry_link_dir, "tool.wasm"),
  )
  let entry_link_error = match
    read_tool_candidate_artifact(entry_link_home, id) {
    Ok(_) => fail("symlinked candidate wasm must be refused")
    Err(error) => error
  }
  tw_check(
    entry_link_error.contains("wasm") &&
    (
      entry_link_error.contains("regular file") ||
      entry_link_error.contains("symlink")
    ),
    "symlinked wasm error: " + entry_link_error,
  )

  // Case 5: the tools root itself is a symlink.
  let tools_link_home = join_path(home, "tools-link")
  tw_mkdir(tools_link_home)
  write_fixture(
    tools_link_home,
    "alt/tools/candidates/" + id + "/tool.manifest.json",
    manifest_text,
  )
  write_fixture_bytes(
    tools_link_home,
    "alt/tools/candidates/" + id + "/tool.wasm",
    wasm,
  )
  tw_symlink(
    join_path(join_path(tools_link_home, "alt"), "tools"),
    join_path(tools_link_home, "tools"),
  )
  let tools_link_error = match
    read_tool_candidate_artifact(tools_link_home, id) {
    Ok(_) => fail("symlinked tools root must be refused")
    Err(error) => error
  }
  tw_check(
    tools_link_error.contains("tool directory") &&
    (
      tools_link_error.contains("real directory") ||
      tools_link_error.contains("symlink")
    ),
    "symlinked tools root error: " + tools_link_error,
  )

  // Case 6: sync refuses a symlinked active root and a symlinked tools root, and never
  // removes entries behind the link.
  let active_link_home = join_path(home, "active-link")
  write_fixture(active_link_home, "alt/active/keep/sentinel.txt", "sentinel")
  tw_mkdir(join_path(active_link_home, "tools"))
  tw_symlink(
    join_path(join_path(active_link_home, "alt"), "active"),
    join_path(join_path(active_link_home, "tools"), "active"),
  )
  let active_link_error = match sync_active_tools(active_link_home, []) {
    Ok(_) => fail("symlinked active root must be refused")
    Err(error) => error
  }
  tw_check(
    active_link_error.contains("active") &&
    (
      active_link_error.contains("not a directory") ||
      active_link_error.contains("symlink")
    ),
    "symlinked active root error: " + active_link_error,
  )
  tw_check(
    tw_exists(join_path(active_link_home, "alt/active/keep/sentinel.txt")),
    "symlinked active root target is untouched",
  )

  let sync_tools_link_home = join_path(home, "sync-tools-link")
  write_fixture(
    sync_tools_link_home, "alt/tools/active/keep/sentinel.txt", "sentinel",
  )
  tw_symlink(
    join_path(join_path(sync_tools_link_home, "alt"), "tools"),
    join_path(sync_tools_link_home, "tools"),
  )
  let sync_tools_link_error = match
    sync_active_tools(sync_tools_link_home, []) {
    Ok(_) => fail("symlinked tools root must be refused by sync")
    Err(error) => error
  }
  tw_check(
    sync_tools_link_error.contains("tools") &&
    (
      sync_tools_link_error.contains("not a directory") ||
      sync_tools_link_error.contains("symlink")
    ),
    "symlinked tools root sync error: " + sync_tools_link_error,
  )
  tw_check(
    tw_exists(
      join_path(sync_tools_link_home, "alt/tools/active/keep/sentinel.txt"),
    ),
    "symlinked tools root target is untouched",
  )

  // Case 7: sync unlinks a symlinked active entry without following it or touching its
  // target, while the desired tool stays materialized.
  let entry_remove_home = join_path(home, "entry-remove")
  let entry_remove_id = "tl_" + "b".repeat(24)
  tw_store_candidate(
    entry_remove_home, entry_remove_id, "alpha", "1.0.0", permissions, wasm,
  )
  let entry_remove_specs = [
    ToolActiveSpec::{ name: "alpha", tool_id: entry_remove_id, },
  ]
  match sync_active_tools(entry_remove_home, entry_remove_specs) {
    Ok(_) => ()
    Err(error) => fail("materializing alpha failed: " + error)
  }
  let entry_remove_active = join_path(
    join_path(entry_remove_home, "tools"),
    "active",
  )
  write_fixture(entry_remove_home, "alt/target/sentinel.txt", "keep")
  tw_symlink(
    join_path(join_path(entry_remove_home, "alt"), "target"),
    join_path(entry_remove_active, "linked"),
  )
  match sync_active_tools(entry_remove_home, entry_remove_specs) {
    Ok(_) => ()
    Err(error) => fail("sync with a symlinked active entry failed: " + error)
  }
  tw_check(
    tw_exists(join_path(entry_remove_home, "alt/target/sentinel.txt")),
    "symlinked active entry target is untouched",
  )
  let entry_remove_names = tw_byte_sorted_dir(entry_remove_active)
  assert_eq(entry_remove_names.length(), 1)
  assert_eq(entry_remove_names[0], "alpha")
}

///|
async test "tools: sync_active_tools materializes the desired set, removes stale entries and is idempotent" {
  let home = fixture_root("tools-sync-basic")
  defer cleanup_tree(home)
  // Empty desired set on a fresh home: neither tools/ nor tools/active/ is created.
  match sync_active_tools(home, []) {
    Ok(_) => ()
    Err(error) => fail("empty sync on a fresh home failed: " + error)
  }
  tw_check(
    !tw_exists(join_path(home, "tools")),
    "empty sync creates no tools root",
  )
  let permissions = tw_empty_forge_permissions()
  let alpha_wasm = tw_wasm_v1()
  let beta_wasm = tw_wasm_v2()
  let gamma_wasm = @utf8.encode("test-wasm-bytes-gamma")
  let alpha_id = "tl_" + "a".repeat(24)
  let beta_id = "tl_" + "b".repeat(24)
  let gamma_id = "tl_" + "c".repeat(24)
  tw_store_candidate(home, alpha_id, "alpha", "1.0.0", permissions, alpha_wasm)
  tw_store_candidate(home, beta_id, "beta", "0.2.0", permissions, beta_wasm)
  tw_store_candidate(home, gamma_id, "gamma", "0.3.0", permissions, gamma_wasm)
  let active_root = join_path(join_path(home, "tools"), "active")
  let alpha_beta = [
    ToolActiveSpec::{ name: "alpha", tool_id: alpha_id, },
    ToolActiveSpec::{ name: "beta", tool_id: beta_id, },
  ]
  let alpha_beta_gamma = [
    ToolActiveSpec::{ name: "alpha", tool_id: alpha_id, },
    ToolActiveSpec::{ name: "beta", tool_id: beta_id, },
    ToolActiveSpec::{ name: "gamma", tool_id: gamma_id, },
  ]
  let alpha_only = [ToolActiveSpec::{ name: "alpha", tool_id: alpha_id, }]
  match sync_active_tools(home, alpha_beta) {
    Ok(_) => ()
    Err(error) => fail("first sync failed: " + error)
  }
  let first_names = tw_byte_sorted_dir(active_root)
  assert_eq(first_names.length(), 2)
  assert_eq(first_names[0], "alpha")
  assert_eq(first_names[1], "beta")
  let alpha_dir = tool_active_dir(home, "alpha")
  tw_assert_mode(alpha_dir, "755")
  tw_assert_mode(join_path(alpha_dir, tool_manifest_filename), "644")
  tw_assert_mode(join_path(alpha_dir, "tool.wasm"), "644")
  assert_eq(
    @afs.read_text(join_path(alpha_dir, tool_manifest_filename)) catch {
      _ => ""
    },
    tw_manifest_text("alpha", "1.0.0", permissions, alpha_wasm),
  )
  tw_check(
    (@afs.read_binary(join_path(alpha_dir, "tool.wasm")) catch { _ => b"" }) ==
    alpha_wasm,
    "alpha wasm bytes",
  )
  tw_check(
    (@afs.read_binary(join_path(tool_active_dir(home, "beta"), "tool.wasm")) catch {
      _ => b""
    }) ==
    beta_wasm,
    "beta wasm bytes",
  )

  // Repeat sync is idempotent: same entries/contents, no staging leftovers.
  match sync_active_tools(home, alpha_beta) {
    Ok(_) => ()
    Err(error) => fail("repeat sync failed: " + error)
  }
  let repeat_names = tw_byte_sorted_dir(active_root)
  assert_eq(repeat_names.length(), 2)
  assert_eq(repeat_names[0], "alpha")
  assert_eq(repeat_names[1], "beta")
  assert_eq(
    @afs.read_text(join_path(alpha_dir, tool_manifest_filename)) catch {
      _ => ""
    },
    tw_manifest_text("alpha", "1.0.0", permissions, alpha_wasm),
  )

  // Materialize a third tool, then add hidden staging leftovers, an orphan dir, a stray file
  // and a sibling tools/state dir; a narrower desired set removes the revoked tool and every
  // stale/orphan/hidden entry without touching tools/state or candidates.
  match sync_active_tools(home, alpha_beta_gamma) {
    Ok(_) => ()
    Err(error) => fail("three-tool sync failed: " + error)
  }
  tw_mkdir(join_path(active_root, ".tmp-alpha-deadbeef"))
  tw_mkdir(join_path(active_root, ".old-beta-cafebabe"))
  tw_mkdir(join_path(active_root, "orphan"))
  write_fixture(home, "tools/active/orphan/leftover.txt", "x")
  write_fixture(home, "tools/active/stray.txt", "stray")
  write_fixture(home, "tools/state/idempotency.json", "{}")
  match sync_active_tools(home, alpha_only) {
    Ok(_) => ()
    Err(error) => fail("revoking sync failed: " + error)
  }
  let revoked_names = tw_byte_sorted_dir(active_root)
  assert_eq(revoked_names.length(), 1)
  assert_eq(revoked_names[0], "alpha")
  tw_check(
    tw_exists(join_path(join_path(home, "tools"), "state/idempotency.json")),
    "tools/state is not touched",
  )
  tw_check(
    tw_exists(tool_candidate_dir(home, beta_id)) &&
    tw_exists(tool_candidate_dir(home, gamma_id)),
    "sync never deletes candidates",
  )

  // Empty specs on an existing active root removes every entry and leaves the empty root.
  match sync_active_tools(home, []) {
    Ok(_) => ()
    Err(error) => fail("empty sync on an existing active root failed: " + error)
  }
  tw_check(tw_exists(active_root), "empty active root is kept")
  assert_eq(tw_byte_sorted_dir(active_root).length(), 0)
  // A later sync materializes again.
  match sync_active_tools(home, alpha_beta) {
    Ok(_) => ()
    Err(error) => fail("re-sync after empty failed: " + error)
  }
  let final_names = tw_byte_sorted_dir(active_root)
  assert_eq(final_names.length(), 2)
  assert_eq(final_names[0], "alpha")
  assert_eq(final_names[1], "beta")
}

///|
async test "tools: sync_active_tools validates specs up front and keeps last-good active dirs on per-tool failures" {
  let home = fixture_root("tools-sync-failures")
  defer cleanup_tree(home)
  let permissions = tw_empty_forge_permissions()
  let wasm = tw_wasm_v1()
  let good_id = "tl_" + "1".repeat(24)
  let bad_id = "tl_" + "2".repeat(24)
  let huge_id = "tl_" + "3".repeat(24)
  let gone_id = "tl_" + "4".repeat(24)
  let revoked_id = "tl_" + "5".repeat(24)
  tw_store_candidate(home, good_id, "good", "1.0.0", permissions, wasm)
  tw_store_candidate(home, bad_id, "bad", "1.0.0", permissions, wasm)
  tw_store_candidate(home, huge_id, "huge", "1.0.0", permissions, wasm)
  tw_store_candidate(home, gone_id, "gone", "1.0.0", permissions, wasm)
  tw_store_candidate(home, revoked_id, "revoked", "1.0.0", permissions, wasm)
  let all = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "bad", tool_id: bad_id, },
    ToolActiveSpec::{ name: "huge", tool_id: huge_id, },
    ToolActiveSpec::{ name: "gone", tool_id: gone_id, },
    ToolActiveSpec::{ name: "revoked", tool_id: revoked_id, },
  ]
  match sync_active_tools(home, all) {
    Ok(_) => ()
    Err(error) => fail("initial sync failed: " + error)
  }
  let active_root = join_path(join_path(home, "tools"), "active")

  // Spec validation happens before any removal: invalid names and duplicate names/ids leave
  // the existing active set untouched.
  for bad_name in ["Bad", "../escape", "a/b", "_demo", ""] {
    let error = match
      sync_active_tools(home, [
        ToolActiveSpec::{ name: bad_name, tool_id: good_id, },
      ]) {
      Ok(_) =>
        fail("invalid active tool name accepted: " + debug_quote(bad_name))
      Err(error) => error
    }
    tw_check(
      error.contains("invalid tool name"),
      "invalid name error: " + error,
    )
  }
  let duplicate_names = match
    sync_active_tools(home, [
      ToolActiveSpec::{ name: "good", tool_id: good_id, },
      ToolActiveSpec::{ name: "good", tool_id: bad_id, },
    ]) {
    Ok(_) => fail("duplicate active tool names must be refused")
    Err(error) => error
  }
  tw_check(
    duplicate_names.contains("duplicate active tool name") &&
    duplicate_names.contains("\"good\""),
    "duplicate names error: " + duplicate_names,
  )
  let duplicate_ids = match
    sync_active_tools(home, [
      ToolActiveSpec::{ name: "good", tool_id: good_id, },
      ToolActiveSpec::{ name: "alias", tool_id: good_id, },
    ]) {
    Ok(_) => fail("duplicate active tool ids must be refused")
    Err(error) => error
  }
  tw_check(
    duplicate_ids.contains("duplicate active tool id") &&
    duplicate_ids.contains(good_id),
    "duplicate ids error: " + duplicate_ids,
  )
  tw_check(
    tw_exists(tool_active_dir(home, "revoked")),
    "invalid/duplicate specs do not remove active entries",
  )

  // A non-directory active root (a regular file) is refused without touching it.
  let file_root_home = join_path(home, "file-root")
  write_fixture(file_root_home, "tools/active", "not a directory")
  let file_root_error = match sync_active_tools(file_root_home, []) {
    Ok(_) => fail("file active root must be refused")
    Err(error) => error
  }
  tw_check(
    file_root_error.contains("is not a directory"),
    "file active root error: " + file_root_error,
  )
  assert_eq(
    @afs.read_text(join_path(file_root_home, "tools/active")) catch {
      _ => ""
    },
    "not a directory",
  )

  // Corrupt one candidate's wasm, oversize another's manifest and delete a third candidate;
  // drop revoked from the desired set.
  write_fixture_bytes(
    home,
    "tools/candidates/" + bad_id + "/tool.wasm",
    tw_wasm_v2(),
  )
  write_fixture(
    home,
    "tools/candidates/" + huge_id + "/tool.manifest.json",
    "{\"a\":\"" + "x".repeat(262200) + "\"}",
  )
  match remove_tool_candidate(home, gone_id) {
    Ok(_) => ()
    Err(error) => fail("removing gone candidate failed: " + error)
  }
  let desired = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "bad", tool_id: bad_id, },
    ToolActiveSpec::{ name: "huge", tool_id: huge_id, },
    ToolActiveSpec::{ name: "gone", tool_id: gone_id, },
  ]
  let error = match sync_active_tools(home, desired) {
    Ok(_) => fail("partial-failure sync must return an error")
    Err(error) => error
  }
  tw_check(
    error.contains("could not materialize active tool \"bad\":") &&
    error.contains("candidate wasm sha256 does not match the manifest"),
    "bad candidate error: " + error,
  )
  tw_check(
    error.contains("could not materialize active tool \"huge\":") &&
    error.contains("candidate tool manifest is too large"),
    "huge candidate error: " + error,
  )
  tw_check(
    error.contains("could not materialize active tool \"gone\":") &&
    error.contains("does not exist"),
    "missing candidate error: " + error,
  )
  tw_check(
    !error.contains("could not materialize active tool \"good\""),
    "valid tool must not error: " + error,
  )

  // Undesired entries are removed even when desired tools fail; failed desired tools keep
  // their last-good active directories; the valid tool is materialized; no leftovers remain.
  tw_check(
    !tw_exists(tool_active_dir(home, "revoked")),
    "revoked active dir removed despite failures",
  )
  let failure_names = tw_byte_sorted_dir(active_root)
  assert_eq(failure_names.length(), 4)
  for name in ["good", "bad", "huge", "gone"] {
    tw_check(tw_exists(tool_active_dir(home, name)), "active dir kept: " + name)
  }
  assert_eq(
    @afs.read_text(
      join_path(tool_active_dir(home, "bad"), tool_manifest_filename),
    ) catch {
      _ => ""
    },
    tw_manifest_text("bad", "1.0.0", permissions, wasm),
  )
  tw_check(
    (@afs.read_binary(join_path(tool_active_dir(home, "bad"), "tool.wasm")) catch {
      _ => b""
    }) ==
    wasm,
    "failed bad tool keeps its last-good wasm bytes",
  )
  assert_eq(
    @afs.read_text(
      join_path(tool_active_dir(home, "gone"), tool_manifest_filename),
    ) catch {
      _ => ""
    },
    tw_manifest_text("gone", "1.0.0", permissions, wasm),
  )
  tw_check(
    (@afs.read_binary(join_path(tool_active_dir(home, "huge"), "tool.wasm")) catch {
      _ => b""
    }) ==
    wasm,
    "failed huge tool keeps its last-good wasm bytes",
  )
  tw_check(
    tw_exists(tool_candidate_dir(home, revoked_id)),
    "revoking an active tool never deletes its candidate",
  )

  // Fixing the bad candidate and shrinking the desired set repairs cleanly.
  write_fixture_bytes(home, "tools/candidates/" + bad_id + "/tool.wasm", wasm)
  let repaired = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "bad", tool_id: bad_id, },
  ]
  match sync_active_tools(home, repaired) {
    Ok(_) => ()
    Err(error) => fail("repair sync failed: " + error)
  }
  let repaired_names = tw_byte_sorted_dir(active_root)
  assert_eq(repaired_names.length(), 2)
  assert_eq(repaired_names[0], "bad")
  assert_eq(repaired_names[1], "good")
}

///|
async test "tools: sync_active_tools requires the candidate manifest name to match the desired tool name" {
  let home = fixture_root("tools-sync-name-mismatch")
  defer cleanup_tree(home)
  let permissions = tw_empty_forge_permissions()
  let wasm = tw_wasm_v1()
  let spare_wasm = @utf8.encode("test-wasm-bytes-spare")
  let good_id = "tl_" + "a".repeat(24)
  let kept_id = "tl_" + "b".repeat(24)
  let spare_id = "tl_" + "c".repeat(24)
  let revoked_id = "tl_" + "d".repeat(24)
  tw_store_candidate(home, good_id, "good", "1.0.0", permissions, wasm)
  tw_store_candidate(home, kept_id, "kept", "1.0.0", permissions, wasm)
  tw_store_candidate(home, spare_id, "spare", "2.0.0", permissions, spare_wasm)
  tw_store_candidate(home, revoked_id, "revoked", "1.0.0", permissions, wasm)
  let active_root = join_path(join_path(home, "tools"), "active")
  let initial = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "kept", tool_id: kept_id, },
    ToolActiveSpec::{ name: "revoked", tool_id: revoked_id, },
  ]
  match sync_active_tools(home, initial) {
    Ok(_) => ()
    Err(error) => fail("initial sync failed: " + error)
  }
  let kept_dir = tool_active_dir(home, "kept")
  let kept_manifest = tw_manifest_text("kept", "1.0.0", permissions, wasm)
  assert_eq(
    @afs.read_text(join_path(kept_dir, tool_manifest_filename)) catch {
      _ => ""
    },
    kept_manifest,
  )
  tw_check(
    (@afs.read_binary(join_path(kept_dir, "tool.wasm")) catch { _ => b"" }) ==
    wasm,
    "kept initial wasm bytes",
  )

  // Re-point desired names at candidates whose manifest names differ: `kept` keeps its
  // last-good active dir, `brandnew` gets no dir materialized, `good` still materializes and
  // `revoked` is still removed.
  let mismatched = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "kept", tool_id: spare_id, },
    ToolActiveSpec::{ name: "brandnew", tool_id: kept_id, },
  ]
  let error = match sync_active_tools(home, mismatched) {
    Ok(_) => fail("manifest name mismatch must fail")
    Err(error) => error
  }
  tw_check(
    error.contains(
      "could not materialize active tool \"kept\": candidate manifest names tool \"spare\", not the desired active tool name \"kept\"",
    ),
    "kept mismatch error: " + error,
  )
  tw_check(
    error.contains(
      "could not materialize active tool \"brandnew\": candidate manifest names tool \"kept\", not the desired active tool name \"brandnew\"",
    ),
    "brandnew mismatch error: " + error,
  )
  tw_check(
    !error.contains("could not materialize active tool \"good\""),
    "valid tool must not error: " + error,
  )
  let names = tw_byte_sorted_dir(active_root)
  assert_eq(names.length(), 2)
  assert_eq(names[0], "good")
  assert_eq(names[1], "kept")
  tw_check(
    !tw_exists(tool_active_dir(home, "brandnew")),
    "name-mismatched candidate is not materialized under the desired name",
  )
  tw_check(
    !tw_exists(tool_active_dir(home, "revoked")),
    "revoked active dir removed despite name mismatches",
  )
  // The last-good kept dir is unchanged: spare's manifest/wasm were not written into it.
  assert_eq(
    @afs.read_text(join_path(kept_dir, tool_manifest_filename)) catch {
      _ => ""
    },
    kept_manifest,
  )
  tw_check(
    (@afs.read_binary(join_path(kept_dir, "tool.wasm")) catch { _ => b"" }) ==
    wasm,
    "kept last-good wasm bytes preserved",
  )
  // Candidates are untouched.
  tw_check(
    tw_exists(tool_candidate_dir(home, spare_id)) &&
    tw_exists(tool_candidate_dir(home, kept_id)),
    "candidates remain after name mismatches",
  )
  // A subsequent valid sync succeeds and leaves the same desired set.
  let repaired = [
    ToolActiveSpec::{ name: "good", tool_id: good_id, },
    ToolActiveSpec::{ name: "kept", tool_id: kept_id, },
  ]
  match sync_active_tools(home, repaired) {
    Ok(_) => ()
    Err(error) => fail("repair sync failed: " + error)
  }
  let repaired_names = tw_byte_sorted_dir(active_root)
  assert_eq(repaired_names.length(), 2)
  assert_eq(repaired_names[0], "good")
  assert_eq(repaired_names[1], "kept")
}
