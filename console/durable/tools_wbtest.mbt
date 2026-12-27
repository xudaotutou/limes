///|
/// Whitebox tests for `tools.mbt` (ADR 0033 Phase 1; durable owner from ADR 0037
/// Phase 2): manifest validation, permission emptiness (including the full forge-style
/// empty grammar), path/symlink/digest/size checks, candidate/active materialization and
/// modes.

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
