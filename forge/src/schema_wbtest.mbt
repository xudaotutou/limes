// The builder's side of the shared validity corpus (ADR 0022 §3). The engine here
// executes the checked-in schema; the independent Rust parser in
// `crates/tool-contract` is held to the same verdicts through the same fixtures,
// so no language can quietly widen or narrow the format.

///|
fn corpus_root() -> String {
  "../tests/fixtures/schemas/tool-manifest"
}

///|
fn corpus_index(kind : String) -> Array[String] raise {
  let path = join_path(corpus_root(), "index.json")
  let object = json_object(parse_json(read_text(path), path), path)
  let items = match object.get(kind) {
    Some(@json.Json::Array(items)) => items
    _ => fail("\{path}: no \{kind} array")
  }
  let names : Array[String] = []
  for item in items {
    match item {
      @json.Json::String(name) => names.push(name)
      _ => fail("\{path}: \{kind} entries must be strings")
    }
  }
  names
}

///|
fn corpus_document(kind : String, name : String) -> @json.Json raise {
  let path = join_path(join_path(corpus_root(), kind), name)
  parse_json(read_text(path), path)
}

///|
/// The builder's validation, as a boolean for the corpus loop.
fn accepts_manifest(value : @json.Json) -> Bool {
  let mut rejected = false
  validate_manifest(value, "corpus") catch {
    _ => rejected = true
  }
  !rejected
}

///|
test "the embedded schema is the checked-in schema file" {
  let file = read_text("../schemas/tool-manifest.v1.json")
  assert_eq(tool_manifest_schema_json, file)
}

///|
test "the corpus's valid manifests are accepted by the builder" {
  let schema = manifest_schema()
  for name in corpus_index("valid") {
    let document = corpus_document("valid", name)
    assert_eq(schema.valid(document), true)
    assert_eq(accepts_manifest(document), true)
  }
}

///|
test "the corpus's invalid manifests are refused by the builder" {
  let schema = manifest_schema()
  for name in corpus_index("invalid") {
    let document = corpus_document("invalid", name)
    assert_eq(schema.valid(document), false)
    if accepts_manifest(document) {
      fail("\{name} must be refused by the builder")
    }
  }
}

///|
test "the schema refuses a permission domain it does not know" {
  let schema = manifest_schema()
  let document = @json.parse(
    "{\"schemaVersion\":1,\"name\":\"t\",\"version\":\"1\",\"description\":\"\",\"entry\":\"tool.wasm\",\"runtime\":\"moonrun-v1\",\"inputSchema\":{},\"permissions\":{\"clock\":{}},\"sourceSha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"wasmSha256\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}",
  ) catch {
    _ => fail("corpus document is not JSON")
  }
  assert_eq(schema.valid(document), false)
}
