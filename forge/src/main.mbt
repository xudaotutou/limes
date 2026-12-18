///| `limes-forge` — build a `.mbtx` into a verified Limes tool artifact.
///
/// usage:
///   limes-forge build <tool-dir>
///   limes-forge test <tool-dir> [input.json]
///   limes-forge pack <tool-dir>
///   limes-forge inspect <tool-dir>
///
/// A tool directory contains `tool.json` and a `.mbtx` entry (default
/// `src/main.mbtx`). Forge invokes the MoonBit build tool, writes `tool.wasm`
/// and `tool.manifest.json`, then tests the artifact through the same runtime
/// contract as `limes-toolhost`. It never holds provider or MCP credentials.
///
/// This is the MoonBit port of `crates/forge` (ADR 0022 §3: the tool plane is
/// MoonBit first; the Rust toolhost stays as the digest verifier).

///|
let usage : String = "limes-forge — build Limes tool artifacts from MoonBit .mbtx sources\n\nusage:\n  limes-forge build <tool-dir>\n  limes-forge test <tool-dir> [input.json]\n  limes-forge pack <tool-dir>\n  limes-forge inspect <tool-dir>\n\nenvironment:\n  LIMES_MOON     moon executable (default: moon)\n  LIMES_MOONRUN  moonrun executable (default: moonrun)\n\n"

///|
/// The builder's only error type: one message, printed by `main` and followed by
/// a non-zero exit.
priv suberror ForgeFailure {
  ForgeFailure(String)
}

///|
/// Abort with a message. `T` makes it usable where a value is expected.
fn[T] fail(message : String) -> T raise {
  raise ForgeFailure(message)
}

///|
/// Abort from statement position.
fn stop(message : String) -> Unit raise {
  raise ForgeFailure(message)
}

///|
/// Use the environment variable when it is set and non-empty, else the fallback.
fn env_or(name : String, fallback : String) -> String {
  match @env.get_env_var(name) {
    Some(value) if value.length() > 0 => value
    _ => fallback
  }
}

///|
/// The `<tool-dir>` positional argument every command takes.
fn tool_dir(args : Array[String], command : String) -> String raise {
  match args.get(0) {
    Some(dir) if dir.length() > 0 => dir
    _ => fail("\{command} needs a <tool-dir>\n\n\{usage}")
  }
}

///|
/// Read a text file, naming the path in the error.
fn read_text(path : String) -> String raise {
  @fs.read_file_to_string(path) catch {
    @fs.IOError(message) => fail("reading \{path}: \{message}")
  }
}

///|
/// The command dispatch. Arguments include the program name at index 0.
async fn dispatch(args : Array[String]) -> Unit {
  let command = if args.length() > 1 { args[1] } else { "" }
  let rest = tail(args, 2)
  match command {
    "build" => build(rest)
    "test" => verify_artifact(rest)
    "pack" => pack(rest)
    "inspect" => inspect(rest)
    "--help" => println(usage)
    "-h" => println(usage)
    _ =>
      if command.length() == 0 {
        println(usage)
      } else {
        stop("unknown command \"\{command}\"\n\n\{usage}")
      }
  }
}

///|
async fn main {
  dispatch(@env.args()) catch {
    error => {
      eprintln("limes-forge: \{error.to_string()}")
      @env.exit(1)
    }
  }
}

///|
/// Build one tool directory into `dist/tool.manifest.json` + `dist/tool.wasm`.
async fn build(args : Array[String]) -> Unit {
  let dir = tool_dir(args, "build")
  let config_path = join_path(dir, "tool.json")
  let config = ToolConfig::parse(read_text(config_path), config_path)
  // The schema requires objects here; catch it before spending a moon build.
  match config.input_schema {
    @json.Json::Object(_) => ()
    _ => stop("tool.json: inputSchema must be a JSON object")
  }
  match config.permissions {
    @json.Json::Object(_) => ()
    _ => stop("tool.json: permissions must be a JSON object")
  }
  let source_rel = config.entry
  if !valid_relative_entry(source_rel) {
    stop("source entry must be a relative path without '..'")
  }
  let source = join_path(dir, source_rel)
  if !@fs.path_exists(source) {
    stop("source entry \{source} does not exist")
  }
  if @fs.is_dir(source) {
    stop("source entry \{source} is a directory")
  }
  // A failed build must not leave an older artifact looking publishable.
  let artifact_dir = join_path(dir, "dist")
  if @fs.path_exists(artifact_dir) {
    remove_dir_all(artifact_dir)
  }
  let moon = env_or("LIMES_MOON", "moon")
  let compiled = @process.run(
    moon,
    ["build", "--target", "wasm", source_rel],
    cwd=dir,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    _ => fail("running \{moon}")
  }
  if compiled.exit_code != 0 {
    let detail = @utf8.decode_lossy(compiled.stderr_binary()).trim()
    if detail.length() > 0 {
      stop("moon build failed for \{source}: \{detail}")
    }
    stop("moon build failed for \{source}")
  }
  let wasm = find_single_wasm(dir)
  ensure_dir(artifact_dir)
  let tool_wasm = join_path(artifact_dir, "tool.wasm")
  copy_file(wasm, tool_wasm)
  let wasm_sha256 = sha256_file(tool_wasm)
  let source_sha256 = sha256_file(source)
  let manifest = build_manifest(
    config, artifact_dir, wasm_sha256, source_sha256,
  )
  let manifest_path = join_path(artifact_dir, "tool.manifest.json")
  // The builder applies the same schema the verifier reads: a manifest this
  // binary cannot justify against the format is never published.
  validate_manifest(manifest, manifest_path)
  write_text(manifest_path, manifest.stringify(indent=2))
  println("built \{manifest_path}")
  println("wasm  \{tool_wasm}")
  println("sha256 \{wasm_sha256}")
}

///|
/// Build, then run the artifact through the same JSON-in/JSON-out contract as
/// toolhost: the builder must not certify what the runner cannot execute.
async fn verify_artifact(args : Array[String]) -> Unit {
  let dir = tool_dir(args, "test")
  let input_path = args.get(1)
  build([dir])
  let manifest_path = join_path(join_path(dir, "dist"), "tool.manifest.json")
  let input = match input_path {
    Some(path) => read_text(path)
    None => "{\"arguments\":{}}"
  }
  let toolhost = env_or("LIMES_TOOLHOST", "limes-toolhost")
  // toolhost reads its tool call from stdin; a file keeps the child's stdin a real
  // stream without a second task to feed it.
  let stdin_path = join_path(join_path(dir, "dist"), "forge-stdin.json")
  write_text(stdin_path, input)
  let executed = @process.run(
    toolhost,
    ["run", manifest_path],
    stdin=FromFile(stdin_path),
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    _ => fail("running \{toolhost}")
  }
  @fs.remove_file(stdin_path) catch {
    _ => ()
  }
  println(@utf8.decode_lossy(executed.stdout_binary()))
  eprintln(@utf8.decode_lossy(executed.stderr_binary()))
  if executed.exit_code != 0 {
    stop("tool artifact test failed with exit \{executed.exit_code}")
  }
  println("tool artifact test passed")
}

///|
/// The v1 "pack" is the `dist` directory itself: manifest + Wasm + digest.
/// OCI/registry packaging is deliberately outside the builder's authority.
fn pack(args : Array[String]) -> Unit raise {
  let dir = tool_dir(args, "pack")
  let manifest_path = join_path(join_path(dir, "dist"), "tool.manifest.json")
  if !@fs.path_exists(manifest_path) {
    stop("no built artifact at \{manifest_path}; run `limes-forge build` first")
  }
  println("packed \{join_path(dir, "dist")}")
}

///|
/// Print a built manifest after re-checking it against the same rules the
/// verifier applies.
fn inspect(args : Array[String]) -> Unit raise {
  let dir = tool_dir(args, "inspect")
  let manifest_path = join_path(join_path(dir, "dist"), "tool.manifest.json")
  let value = parse_json(read_text(manifest_path), manifest_path)
  validate_manifest(value, manifest_path)
  println(value.stringify(indent=2))
}

///|
/// Arguments after the command word.
fn tail(args : Array[String], from : Int32) -> Array[String] {
  let rest : Array[String] = []
  for index = from; index < args.length(); index = index + 1 {
    rest.push(args[index])
  }
  rest
}
