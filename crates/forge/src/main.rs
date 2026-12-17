//! `limes-forge` — build a `.mbtx` into a verified Limes tool artifact.
//!
//! usage:
//!   limes-forge build <tool-dir>
//!   limes-forge test <tool-dir>
//!   limes-forge pack <tool-dir>
//!
//! A tool directory contains `tool.json` and a `.mbtx` entry (default
//! `src/main.mbtx`). Forge invokes the MoonBit build tool, writes `tool.wasm`
//! and `tool.manifest.json`, then tests the artifact through the same runtime
//! contract as toolhost. It never holds provider or MCP credentials.

use anyhow::{bail, Context, Result};
use limes_tool_contract::{manifest_from_config, sha256_file, ToolConfig, ToolManifest};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const USAGE: &str = "\
limes-forge — build Limes tool artifacts from MoonBit .mbtx sources

usage:
  limes-forge build <tool-dir>
  limes-forge test <tool-dir> [input.json]
  limes-forge pack <tool-dir>
  limes-forge inspect <tool-dir>

environment:
  LIMES_MOON   moon executable (default: moon)
  LIMES_MOONRUN moonrun executable (default: moonrun)
";

fn main() {
    if let Err(error) = real_main() {
        eprintln!("limes-forge: {error:#}");
        std::process::exit(1);
    }
}

fn real_main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("build") => build(&args[1..]),
        Some("test") => test(&args[1..]),
        Some("pack") => pack(&args[1..]),
        Some("inspect") => inspect(&args[1..]),
        Some("--help" | "-h") | None => {
            println!("{USAGE}");
            Ok(())
        }
        Some(other) => bail!("unknown command {other:?}\n\n{USAGE}"),
    }
}

fn build(args: &[String]) -> Result<()> {
    let dir = Path::new(args.first().context("build needs a <tool-dir>")?);
    let config_path = dir.join("tool.json");
    let config_text = fs::read_to_string(&config_path)
        .with_context(|| format!("reading {}", config_path.display()))?;
    let config: ToolConfig = serde_json::from_str(&config_text)
        .with_context(|| format!("parsing {}", config_path.display()))?;
    let source_rel = PathBuf::from(&config.entry);
    if source_rel.is_absolute()
        || source_rel
            .components()
            .any(|part| matches!(part, std::path::Component::ParentDir))
    {
        bail!("source entry must be a relative path without '..'");
    }
    let source = dir.join(&source_rel);
    if !source.is_file() {
        bail!("source entry {} does not exist", source.display());
    }
    // A failed build must not leave an older artifact looking publishable.
    let artifact_dir = dir.join("dist");
    if artifact_dir.exists() {
        fs::remove_dir_all(&artifact_dir)
            .with_context(|| format!("removing stale {}", artifact_dir.display()))?;
    }
    let moon = std::env::var_os("LIMES_MOON")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("moon"));
    let status = Command::new(&moon)
        .arg("build")
        .arg("--target")
        .arg("wasm")
        .arg(&source_rel)
        .current_dir(dir)
        .status()
        .with_context(|| format!("running {}", moon.display()))?;
    if !status.success() {
        bail!("moon build failed for {}", source.display());
    }
    let wasm = find_single_wasm(dir)?;
    fs::create_dir_all(&artifact_dir)?;
    let tool_wasm = artifact_dir.join("tool.wasm");
    fs::copy(&wasm, &tool_wasm)
        .with_context(|| format!("copying {} to {}", wasm.display(), tool_wasm.display()))?;
    let manifest = manifest_from_config(&config, &artifact_dir, &tool_wasm, &source)?;
    let manifest_path = artifact_dir.join("tool.manifest.json");
    fs::write(&manifest_path, serde_json::to_vec_pretty(&manifest)?)?;
    println!("built {}", manifest_path.display());
    println!("wasm  {}", tool_wasm.display());
    println!("sha256 {}", sha256_file(&tool_wasm)?);
    Ok(())
}

fn test(args: &[String]) -> Result<()> {
    let dir = Path::new(args.first().context("test needs a <tool-dir>")?);
    let input_path = args.get(1).map(Path::new);
    build(&args[..1])?;
    let manifest_path = dir.join("dist/tool.manifest.json");
    let input = match input_path {
        Some(path) => {
            fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?
        }
        None => "{\"arguments\":{}}".to_string(),
    };
    let toolhost = std::env::var_os("LIMES_TOOLHOST")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("limes-toolhost"));
    let mut child = Command::new(&toolhost)
        .arg("run")
        .arg(&manifest_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("running {}", toolhost.display()))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input.as_bytes())?;
    }
    let output = child.wait_with_output()?;
    print!("{}", String::from_utf8_lossy(&output.stdout));
    eprint!("{}", String::from_utf8_lossy(&output.stderr));
    if !output.status.success() {
        bail!("tool artifact test failed with {}", output.status);
    }
    println!("tool artifact test passed");
    Ok(())
}

fn pack(args: &[String]) -> Result<()> {
    let dir = Path::new(args.first().context("pack needs a <tool-dir>")?);
    let manifest = dir.join("dist/tool.manifest.json");
    if !manifest.is_file() {
        bail!(
            "no built artifact at {}; run `limes-forge build` first",
            manifest.display()
        );
    }
    // The v1 "pack" is the dist directory itself: manifest + Wasm + digest.
    // OCI/registry packaging is deliberately outside the builder's authority.
    println!("packed {}", dir.join("dist").display());
    Ok(())
}

fn inspect(args: &[String]) -> Result<()> {
    let dir = Path::new(args.first().context("inspect needs a <tool-dir>")?);
    let path = dir.join("dist/tool.manifest.json");
    let manifest = ToolManifest::load(&path)?;
    println!("{}", serde_json::to_string_pretty(&manifest)?);
    Ok(())
}

fn find_single_wasm(root: &Path) -> Result<PathBuf> {
    let mut found = Vec::new();
    find_wasm(root.to_path_buf(), &mut found)?;
    match found.len() {
        0 => bail!("moon build produced no .wasm under {}", root.display()),
        1 => Ok(found.remove(0)),
        _ => {
            found.sort_by_key(|path| fs::metadata(path).and_then(|m| m.modified()).ok());
            Ok(found.pop().unwrap())
        }
    }
}

fn find_wasm(dir: PathBuf, found: &mut Vec<PathBuf>) -> Result<()> {
    if !dir.exists() {
        return Ok(());
    }
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path.is_dir() {
            if path.file_name().and_then(|name| name.to_str()) == Some("dist") {
                continue;
            }
            find_wasm(path, found)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("wasm") {
            found.push(path);
        }
    }
    Ok(())
}
