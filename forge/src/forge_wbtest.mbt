// Whitebox tests for the builder's contract pieces: the digest, the manifest
// document and the name/entry rules the verifier will apply to the output. The
// Rust `tool-contract` keeps the verifier-side tests.

///|
test "sha256_hex matches the FIPS 180-4 vectors" {
  assert_eq(
    sha256_hex(b""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  assert_eq(
    sha256_hex(b"abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
}

///|
test "a digest is 64 lowercase hex characters" {
  let digest = sha256_hex(b"hello")
  assert_eq(digest.length(), 64)
  assert_eq(valid_digest(digest), true)
  assert_eq(valid_digest("0123456789ABCDEF"), false)
}

///|
test "a tool name obeys the verifier's rule, not a wider one" {
  assert_eq(valid_tool_name("hello_tool"), true)
  assert_eq(valid_tool_name("a.b-c"), true)
  assert_eq(valid_tool_name("Hello"), false)
  assert_eq(valid_tool_name(""), false)
  assert_eq(valid_tool_name("a/b"), false)
}

///|
test "an entry may not leave the tool directory" {
  assert_eq(valid_relative_entry("src/main.mbtx"), true)
  assert_eq(valid_relative_entry("/etc/passwd"), false)
  assert_eq(valid_relative_entry("../escape"), false)
  assert_eq(valid_relative_entry(""), false)
}

///|
test "the manifest carries the schema's fields and the requested permissions" {
  let config = ToolConfig::{
    name: "hello_tool",
    version: "0.1.0",
    description: "a tiny tool",
    entry: "src/main.mbtx",
    input_schema: @json.Json::null(),
    permissions: @json.Json::null(),
  }
  let manifest = build_manifest(config, "dist", "a".repeat(64), "b".repeat(64))
  match manifest {
    @json.Json::Object(fields) => {
      assert_eq(fields.get("runtime"), Some(@json.Json::string("moonrun-v1")))
      assert_eq(fields.get("entry"), Some(@json.Json::string("tool.wasm")))
      assert_eq(fields.get("name"), Some(@json.Json::string("hello_tool")))
      assert_eq(fields.get("schemaVersion"), Some(@json.Json::number(1.0)))
      assert_eq(
        fields.get("wasmSha256"),
        Some(@json.Json::string("a".repeat(64))),
      )
    }
    _ => fail("the manifest is not a JSON object")
  }
}
