///| Filesystem and digest helpers for the builder.
///
/// The builder runs in a sandbox with the MoonBit toolchain and nothing else, so
/// every path helper here is deliberately small and forward-slash only; it never
/// shells out (the digest must not depend on `sha256sum` being installed).

///|
/// Join two path segments.
fn join_path(base : String, child : String) -> String {
  base + "/" + child
}

///|
/// Recursively create a directory. The platform `create_dir` is not recursive on
/// the native backend, so the prefixes are created one segment at a time.
fn ensure_dir(path : String) -> Unit raise {
  if @fs.path_exists(path) {
    if !@fs.is_dir(path) {
      stop("\{path} exists and is not a directory")
    }
    return
  }
  let mut current = ""
  let mut first = true
  for view in path.split("/") {
    let part = view.to_owned()
    if part.length() == 0 {
      continue
    }
    if first {
      // An absolute path keeps its leading slash; a Windows drive ("C:") is the
      // first segment as written.
      current = if path.has_prefix("/") { "/" + part } else { part }
      first = false
    } else {
      current = current + "/" + part
    }
    if @fs.path_exists(current) {
      continue
    }
    @fs.create_dir(current) catch {
      @fs.IOError(message) => fail("creating \{current}: \{message}")
    }
  }
}

///|
/// Remove a file or a directory tree.
fn remove_dir_all(path : String) -> Unit raise {
  if !@fs.path_exists(path) {
    return
  }
  if !@fs.is_dir(path) {
    @fs.remove_file(path) catch {
      @fs.IOError(message) => fail("removing \{path}: \{message}")
    }
    return
  }
  let names = @fs.read_dir(path) catch {
    @fs.IOError(message) => fail("reading \{path}: \{message}")
  }
  for name in names {
    if name == "." || name == ".." {
      continue
    }
    remove_dir_all(join_path(path, name))
  }
  @fs.remove_dir(path) catch {
    @fs.IOError(message) => fail("removing \{path}: \{message}")
  }
}

///|
fn copy_file(from : String, to : String) -> Unit raise {
  let bytes = @fs.read_file_to_bytes(from) catch {
    @fs.IOError(message) => fail("reading \{from}: \{message}")
  }
  @fs.write_bytes_to_file(to, bytes) catch {
    @fs.IOError(message) => fail("writing \{to}: \{message}")
  }
}

///|
fn write_text(path : String, text : String) -> Unit raise {
  @fs.write_string_to_file(path, text) catch {
    @fs.IOError(message) => fail("writing \{path}: \{message}")
  }
}

///|
/// The artifact digest, as the manifest records it (64 lowercase hex characters).
fn sha256_hex(data : Bytes) -> String {
  @crypto.bytes_to_hex_string(@crypto.sha256(data))
}

///|
fn sha256_file(path : String) -> String raise {
  let bytes = @fs.read_file_to_bytes(path) catch {
    @fs.IOError(message) => fail("reading \{path}: \{message}")
  }
  sha256_hex(bytes)
}

///|
/// The Wasm the build just produced. `moon build <file>` writes under
/// `<tool-dir>/src/_build/...`, and a stale artifact from another target may be
/// beside it, so the newest one wins when there is more than one.
fn find_single_wasm(root : String) -> String raise {
  let found : Array[String] = []
  collect_wasm(root, found)
  if found.length() == 0 {
    fail("moon build produced no .wasm under \{root}")
  }
  let mut best = found[0]
  for candidate in found {
    if newer_than(candidate, best) {
      best = candidate
    }
  }
  best
}

///|
fn collect_wasm(dir : String, found : Array[String]) -> Unit raise {
  if !@fs.path_exists(dir) || !@fs.is_dir(dir) {
    return
  }
  let names = @fs.read_dir(dir) catch {
    @fs.IOError(message) => fail("reading \{dir}: \{message}")
  }
  for name in names {
    if name == "." || name == ".." {
      continue
    }
    let path = join_path(dir, name)
    if @fs.is_dir(path) {
      // The artifact directory is the builder's output, never its input.
      if name == "dist" {
        continue
      }
      collect_wasm(path, found)
    } else if name.has_suffix(".wasm") {
      found.push(path)
    }
  }
}

///|
fn newer_than(candidate : String, current : String) -> Bool {
  let left = @fs.mtime(candidate) catch { _ => return false }
  let right = @fs.mtime(current) catch { _ => return false }
  left.sec() > right.sec() ||
  (left.sec() == right.sec() && left.nsec() > right.nsec())
}
