///| The tool artifact's config and manifest, in MoonBit.
///
/// `schemas/tool-manifest.v1.json` is the cross-language truth (ADR 0022 §3); this
/// file is the MoonBit side of it — the builder writes a manifest, applies the
/// schema to it before publishing, and the `inspect` command re-validates one.
/// The schema is compiled into the binary (`schema_generated.mbt`, written by
/// `just schemas`) so the builder cannot disagree with the format it implements.
/// The Rust `tool-contract` keeps its own parser for the verifier
/// (`limes-toolhost`); a shared fixture corpus in `tests/fixtures/schemas/`
/// pins both sides to the same verdicts.

///|
/// The only ABI this first version accepts.
let tool_runtime : String = "moonrun-v1"

///|
/// `tool.json`: what a person writes in a tool directory.
struct ToolConfig {
  name : String
  version : String
  description : String
  entry : String
  input_schema : @json.Json
  permissions : @json.Json
}

///|
/// The schema's name rule: `^[a-z][a-z0-9_.-]{0,63}$`.
fn valid_tool_name(name : String) -> Bool {
  let characters = name.to_array()
  if characters.length() == 0 || characters.length() > 64 {
    return false
  }
  for index, character in characters {
    if index == 0 {
      if character < 'a' || character > 'z' {
        return false
      }
    } else {
      let accepted = (character >= 'a' && character <= 'z') ||
        (character >= '0' && character <= '9') ||
        character == '_' ||
        character == '-' ||
        character == '.'
      if !accepted {
        return false
      }
    }
  }
  true
}

///|
/// An entry is a path inside the tool directory: relative, no traversal.
fn valid_relative_entry(entry : String) -> Bool {
  entry.length() > 0 && !entry.has_prefix("/") && !entry.contains("..")
}

///|
fn parse_json(text : String, path : String) -> @json.Json raise {
  @json.parse(text) catch {
    _ => fail("parsing \{path}: invalid JSON")
  }
}

///|
fn json_object(
  value : @json.Json,
  path : String,
) -> Map[String, @json.Json] raise {
  match value {
    @json.Json::Object(fields) => fields
    _ => fail("parsing \{path}: not a JSON object")
  }
}

///|
fn json_string(
  obj : Map[String, @json.Json],
  key : String,
  fallback : String,
) -> String {
  match obj.get(key) {
    Some(@json.Json::String(text)) => text
    _ => fallback
  }
}

///|
fn json_value(obj : Map[String, @json.Json], key : String) -> @json.Json {
  match obj.get(key) {
    Some(value) => value
    None => @json.Json::null()
  }
}

///|
/// Parse and validate a tool directory's `tool.json`.
fn ToolConfig::parse(text : String, path : String) -> ToolConfig raise {
  let obj = json_object(parse_json(text, path), path)
  let name = json_string(obj, "name", "")
  if !valid_tool_name(name) {
    fail(
      "parsing \{path}: tool name must be non-empty lowercase ASCII letters, digits, '.', '_' or '-'",
    )
  }
  let entry = json_string(obj, "entry", "src/main.mbtx")
  if !valid_relative_entry(entry) {
    fail("parsing \{path}: source entry must be a relative path without '..'")
  }
  ToolConfig::{
    name,
    version: json_string(obj, "version", "0.1.0"),
    description: json_string(obj, "description", ""),
    entry,
    input_schema: json_value(obj, "inputSchema"),
    permissions: json_value(obj, "permissions"),
  }
}

///|
/// The manifest document the builder writes (camelCase, per the JSON Schema).
fn build_manifest(
  config : ToolConfig,
  artifact_dir : String,
  wasm_sha256 : String,
  source_sha256 : String,
) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields.set("schemaVersion", @json.Json::number(1.0))
  fields.set("name", @json.Json::string(config.name))
  fields.set("version", @json.Json::string(config.version))
  fields.set("description", @json.Json::string(config.description))
  fields.set("entry", @json.Json::string("tool.wasm"))
  fields.set("runtime", @json.Json::string(tool_runtime))
  fields.set("inputSchema", config.input_schema)
  fields.set("permissions", config.permissions)
  fields.set("sourceSha256", @json.Json::string(source_sha256))
  fields.set("wasmSha256", @json.Json::string(wasm_sha256))
  let builder : Map[String, @json.Json] = Map([])
  builder.set("tool", @json.Json::string("limes-forge"))
  builder.set("artifactDir", @json.Json::string(artifact_dir))
  fields.set("builder", @json.Json::object(builder))
  @json.Json::object(fields)
}

///|
/// The embedded schema, parsed per process. A malformed embedding is a build
/// error of the builder, so it fails closed instead of skipping validation.
fn manifest_schema() -> @moonschema.Schema raise {
  let document = @json.parse(tool_manifest_schema_json) catch {
    _ => fail("embedded schemas/tool-manifest.v1.json is not JSON")
  }
  @moonschema.Schema::new(document) catch {
    _ =>
      fail("embedded schemas/tool-manifest.v1.json is not a usable JSON Schema")
  }
}

///|
/// Apply `schemas/tool-manifest.v1.json` to a manifest document. This is a format
/// check on data, not a policy decision: it cannot grant a tool, a session or a
/// capability — the operator's registry entry and session rules decide that.
fn validate_manifest(value : @json.Json, path : String) -> Unit raise {
  let schema = manifest_schema()
  let faults = schema.faults(value)
  if faults.length() > 0 {
    let first = faults[0]
    fail(
      "\{path}: does not match schemas/tool-manifest.v1.json at \{first.at} (\{first.keyword}): \{first.message}",
    )
  }
}
