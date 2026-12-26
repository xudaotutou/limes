///|
/// Path resolution and containment for the local-first commands, plus UI discovery
/// and browser command selection. Pure path rules take an explicit platform so the
/// Windows branches are testable on any host; the filesystem-touching helpers use
/// the core async fs API.

///|
fn non_empty(get : (String) -> String?, name : String) -> String? {
  match get(name) {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        Some(trimmed)
      }
    }
    None => None
  }
}

///|
pub fn sep_for(platform : String) -> String {
  if platform == "windows" {
    "\\"
  } else {
    "/"
  }
}

///|
pub fn is_separator(c : Char, platform : String) -> Bool {
  if platform == "windows" {
    c == '/' || c == '\\'
  } else {
    c == '/'
  }
}

///|
pub fn path_has_separator(path : String, platform : String) -> Bool {
  for c in path {
    if is_separator(c, platform) {
      return true
    }
  }
  false
}

///|
/// Join a child onto a base with the separator for `platform` (the launcher owns the
/// one shared implementation so both packages agree on every platform).
fn join_path_for(base : String, child : String, platform : String) -> String {
  @launcher.join_path_for(base, child, platform)
}

///|
pub fn is_absolute_path(path : String, platform : String) -> Bool {
  if platform == "windows" {
    if path.has_prefix("\\") || path.has_prefix("/") {
      return true
    }
    // Drive-qualified: X:\ or X:/ (only rooted drive paths).
    if path.length() >= 3 && path.get_char(1) == Some(':') {
      let letter_ok = match path.get_char(0) {
        Some(c) => c.is_ascii_alphabetic()
        None => false
      }
      let sep_ok = match path.get_char(2) {
        Some(c) => c == '/' || c == '\\'
        None => false
      }
      return letter_ok && sep_ok
    }
    false
  } else {
    path.has_prefix("/")
  }
}

///|
/// Collapse repeated and trailing separators (keeping a root), without touching names.
fn clean_separators(path : String, platform : String) -> String {
  let sep = sep_for(platform)
  let chars = path.to_array()
  let buf = StringBuilder()
  let mut previous_sep = false
  for i in 0..<chars.length() {
    let c = chars[i]
    if is_separator(c, platform) {
      if i == 0 || !previous_sep {
        buf.write_char(
          if platform == "windows" && c == '/' {
            '/'
          } else {
            sep_char(platform)
          },
        )
      }
      previous_sep = true
    } else {
      buf.write_char(c)
      previous_sep = false
    }
  }
  let mut text = buf.to_string()
  // Drop trailing separators except for a bare root or drive root.
  while text.length() > 1 && text.has_suffix(sep) {
    let without = text[0:text.length() - 1].to_owned()
    if platform == "windows" &&
      without.length() == 2 &&
      without.get_char(1) == Some(':') {
      break
    }
    text = without
  }
  text
}

///|
fn sep_char(platform : String) -> Char {
  if platform == "windows" {
    '\\'
  } else {
    '/'
  }
}

///|
pub fn basename_for(path : String, platform : String) -> String {
  let chars = path.to_array()
  let mut start = 0
  for i in 0..<chars.length() {
    if is_separator(chars[i], platform) {
      start = i + 1
    }
  }
  if start >= chars.length() {
    return ""
  }
  let buf = StringBuilder()
  for i in start..<chars.length() {
    buf.write_char(chars[i])
  }
  buf.to_string()
}

///|
fn is_root_path(path : String, platform : String) -> Bool {
  let sep = sep_for(platform)
  if path == sep {
    return true
  }
  if platform == "windows" &&
    path.length() == 3 &&
    path.get_char(1) == Some(':') &&
    path.get_char(2) == Some('\\') {
    return true
  }
  false
}

///|
/// The parent of a cleaned absolute path, or None at a root. A relative single
/// component has no useful parent here (the caller already made paths absolute).
pub fn parent_path_for(path : String, platform : String) -> String? {
  let cleaned = clean_separators(path, platform)
  if cleaned.length() == 0 || is_root_path(cleaned, platform) {
    return None
  }
  let chars = cleaned.to_array()
  let mut last_sep = -1
  for i in 0..<chars.length() {
    if is_separator(chars[i], platform) {
      last_sep = i
    }
  }
  if last_sep < 0 {
    return None
  }
  if last_sep == 0 {
    return Some(sep_for(platform))
  }
  // Windows drive root: C:\foo -> C:\
  if platform == "windows" && last_sep == 2 && cleaned.get_char(1) == Some(':') {
    return Some(cleaned[0:2].to_owned() + sep_for(platform))
  }
  let parent = cleaned[0:last_sep].to_owned()
  if parent.length() == 0 {
    None
  } else {
    Some(parent)
  }
}

///|
/// Lexically normalize an absolute or relative path: collapse repeated separators,
/// drop \`.\` and resolve \`..\` without following symlinks. Used after the nearest
/// existing ancestor has been resolved with realpath.
pub fn lexical_normalize(path : String, platform : String) -> String {
  let sep = sep_for(platform)
  let cleaned = clean_separators(path, platform)
  let mut prefix = ""
  let mut start = 0
  if platform == "windows" {
    if cleaned.length() >= 2 && cleaned.get_char(1) == Some(':') {
      prefix = cleaned[0:2].to_owned()
      start = 2
      if cleaned.has_prefix(prefix + "\\") || cleaned.has_prefix(prefix + "/") {
        prefix = prefix + sep
        start = 3
      }
    } else if cleaned.has_prefix("\\\\") {
      prefix = "\\\\"
      start = 2
    } else if cleaned.has_prefix("\\") || cleaned.has_prefix("/") {
      prefix = sep
      start = 1
    }
  } else if cleaned.has_prefix("/") {
    prefix = "/"
    start = 1
  }
  let rest = if start <= cleaned.length() {
    cleaned[start:].to_owned()
  } else {
    ""
  }
  let parts : Array[String] = []
  let mut current = StringBuilder()
  let push_part = fn(part : String) {
    match part {
      "" | "." => ()
      ".." =>
        if parts.length() > 0 && parts[parts.length() - 1] != ".." {
          ignore(parts.pop())
        } else if prefix.length() == 0 {
          parts.push("..")
        }
      _ => parts.push(part)
    }
  }
  for c in rest {
    if is_separator(c, platform) {
      push_part(current.to_string())
      current = StringBuilder()
    } else {
      current.write_char(c)
    }
  }
  push_part(current.to_string())
  let buf = StringBuilder()
  buf.write_string(prefix)
  for i in 0..<parts.length() {
    if i > 0 {
      buf.write_string(sep)
    }
    buf.write_string(parts[i])
  }
  buf.to_string()
}

///|
/// Resolve a path to an absolute, symlink-free path using realpath for the nearest
/// existing ancestor and lexical normalization for the not-yet-created tail. This
/// is what makes containment checks work for a config directory or key file that
/// does not exist yet.
pub async fn resolve_path(cwd : String, path : String) -> String {
  let platform = @launcher.host_platform()
  resolve_path_for(cwd, path, platform)
}

///|
pub async fn resolve_path_for(
  cwd : String,
  path : String,
  platform : String,
) -> String {
  let absolute = if is_absolute_path(path, platform) {
    clean_separators(path, platform)
  } else {
    clean_separators(join_path_for(cwd, path, platform), platform)
  }
  let suffix : Array[String] = []
  let mut current = absolute
  let mut base = ""
  let mut found = false
  while true {
    let exists = @fs.exists(current) catch { _ => false }
    if exists {
      base = @fs.realpath(current) catch { _ => current }
      found = true
      break
    }
    match parent_path_for(current, platform) {
      Some(parent) =>
        if parent == current {
          break
        } else {
          suffix.push(basename_for(current, platform))
          current = parent
        }
      None => break
    }
  }
  let mut result = if found {
    base
  } else if is_absolute_path(absolute, platform) {
    absolute
  } else {
    join_path_for(cwd, absolute, platform)
  }
  let mut i = suffix.length()
  while i > 0 {
    i -= 1
    if suffix[i].length() > 0 {
      result = join_path_for(result, suffix[i], platform)
    }
  }
  lexical_normalize(result, platform)
}

///|
/// Absolute console home: LIMES_HOME when set, else ~/.limes (Windows
/// USERPROFILE/.limes), else the relative .limes fallback the core config uses.
pub fn resolve_home_raw(get : (String) -> String?, platform : String) -> String {
  match non_empty(get, "LIMES_HOME") {
    Some(home) => home
    None => {
      let base_var = if platform == "windows" { "USERPROFILE" } else { "HOME" }
      match non_empty(get, base_var) {
        Some(base) => join_path_for(base, ".limes", platform)
        None => ".limes"
      }
    }
  }
}

///|
/// Raw config directory: --config-dir, LIMES_CONSOLE_CONFIG_DIR, else
/// $HOME/.config/limes (Windows %APPDATA%/limes, fallback
/// %USERPROFILE%/.config/limes). The caller resolves it to an absolute path.
pub fn resolve_config_dir_raw(
  get : (String) -> String?,
  flag : String?,
  platform : String,
) -> Result[String, String] {
  match flag {
    Some(value) =>
      if value.trim().length() > 0 {
        Ok(value.trim().to_owned())
      } else {
        Err("--config-dir must not be empty")
      }
    None =>
      match non_empty(get, "LIMES_CONSOLE_CONFIG_DIR") {
        Some(value) => Ok(value)
        None =>
          if platform == "windows" {
            match non_empty(get, "APPDATA") {
              Some(appdata) => Ok(join_path_for(appdata, "limes", platform))
              None =>
                match non_empty(get, "USERPROFILE") {
                  Some(profile) =>
                    Ok(
                      join_path_for(
                        join_path_for(profile, ".config", platform),
                        "limes",
                        platform,
                      ),
                    )
                  None =>
                    Err(
                      "cannot determine the config directory: set LIMES_CONSOLE_CONFIG_DIR or APPDATA (or pass --config-dir)",
                    )
                }
            }
          } else {
            match non_empty(get, "HOME") {
              Some(home) =>
                Ok(
                  join_path_for(
                    join_path_for(home, ".config", platform),
                    "limes",
                    platform,
                  ),
                )
              None =>
                Err(
                  "cannot determine the config directory: set LIMES_CONSOLE_CONFIG_DIR or HOME (or pass --config-dir)",
                )
            }
          }
      }
  }
}

///|
pub fn config_file_path(config_dir : String, platform : String) -> String {
  join_path_for(config_dir, "config.json", platform)
}

///|
/// Trim trailing separators for comparisons (keeping a root).
fn comparable_path(path : String, platform : String) -> String {
  let cleaned = lexical_normalize(path, platform)
  let sep = sep_for(platform)
  let mut text = cleaned
  while text.length() > 1 && text.has_suffix(sep) {
    let without = text[0:text.length() - 1].to_owned()
    if platform == "windows" &&
      without.length() == 2 &&
      without.get_char(1) == Some(':') {
      break
    }
    text = without
  }
  if platform == "windows" {
    text.to_lower()
  } else {
    text
  }
}

///|
pub fn is_same_path(a : String, b : String, platform : String) -> Bool {
  comparable_path(a, platform) == comparable_path(b, platform)
}

///|
/// True when \`path\` is \`root\` itself or lies below it. Both are normalized first;
/// comparisons are case-insensitive on Windows.
pub fn path_within(path : String, root : String, platform : String) -> Bool {
  let p = comparable_path(path, platform)
  let r = comparable_path(root, platform)
  if p == r {
    return true
  }
  let sep = sep_for(platform)
  if r == sep {
    return p.has_prefix(sep)
  }
  let prefix = if r.has_suffix(sep) { r } else { r + sep }
  p.has_prefix(prefix)
}

///|
/// Refuse obviously unsafe console state homes on Linux `start`: the filesystem root,
/// `/root`, `/tmp`, or the user's `$HOME` directory itself. The state home is mounted
/// read-write at `/state` in the console and session containers and holds sessions,
/// workspaces and the control-plane DB, so it must be a dedicated directory such as
/// `~/.limes` (the default), never a shared/system/user-home directory. The config/home
/// overlap is checked separately by `validate_config_layout`.
pub async fn validate_state_home(
  home : String,
  get : (String) -> String?,
  cwd : String,
  platform : String,
) -> Result[Unit, String] {
  if platform != "linux" {
    return Ok(())
  }
  match non_empty(get, "HOME") {
    Some(raw_home) => {
      let resolved_home = resolve_path_for(cwd, raw_home, platform)
      if is_same_path(home, resolved_home, platform) {
        return Err(
          "the console state home \{@core.debug_quote(home)} is unsafe for limes-console start: it is the user's HOME directory itself (HOME=\{@core.debug_quote(resolved_home)}). The state home is mounted read-write at /state and holds sessions and the control-plane store; use a dedicated directory such as ~/.limes (set LIMES_HOME).",
        )
      }
    }
    None => ()
  }
  let forbidden : Array[(String, String)] = [
    ("/", "the filesystem root"),
    ("/root", "/root (the root user's home)"),
    ("/tmp", "the shared temporary directory /tmp"),
  ]
  for pair in forbidden {
    let (path, reason) = pair
    if is_same_path(home, path, platform) {
      return Err(
        "the console state home \{@core.debug_quote(home)} is unsafe for limes-console start: it is \{reason}. The state home is mounted read-write at /state and holds sessions and the control-plane store; use a dedicated directory such as ~/.limes (set LIMES_HOME).",
      )
    }
  }
  Ok(())
}

///|
/// Refuse a layout where the config dir (holding config.json, the console secret store
/// and the optional git.token) is inside the console home, or where the config dir and
/// home are the same directory. Inputs must already be resolved absolute paths
/// (resolve_path).
pub fn validate_config_layout(
  home : String,
  config_dir : String,
  platform : String,
) -> Result[Unit, String] {
  if is_same_path(home, config_dir, platform) {
    return Err(
      "the config directory \{@core.debug_quote(config_dir)} and the console home \{@core.debug_quote(home)} are the same directory; keep them separate (config.json, the console secret store and git.token must live outside the home, where sessions cannot reach them)",
    )
  }
  if path_within(config_dir, home, platform) {
    return Err(
      "the config directory \{@core.debug_quote(config_dir)} is inside the console home \{@core.debug_quote(home)}; config.json, the console secret store and git.token must live outside the home. Set LIMES_HOME elsewhere or pass --config-dir outside it.",
    )
  }
  if path_within(home, config_dir, platform) {
    return Err(
      "the console home \{@core.debug_quote(home)} is inside the config directory \{@core.debug_quote(config_dir)}; keep the home separate from the directory that holds config.json, the console secret store and git.token. Set LIMES_HOME elsewhere or pass --config-dir outside it.",
    )
  }
  Ok(())
}

///|
async fn is_executable_file(path : String) -> Bool {
  let kind = @fs.kind(path) catch { _ => @fs.FileKind::Unknown }
  let kind_ok = match kind {
    @fs.FileKind::Regular => true
    _ => false
  }
  if !kind_ok {
    return false
  }
  @fs.can_execute(path) catch {
    _ => false
  }
}

///|
/// The directory of the running executable, used for UI discovery relative to the
/// binary. On Linux /proc/self/exe is authoritative even when argv[0] is a bare name
/// on PATH; elsewhere argv[0] is resolved from cwd or PATH, falling back to cwd.
pub async fn executable_dir(
  program : String,
  cwd : String,
  get : (String) -> String?,
  platform : String,
) -> String {
  if platform == "linux" {
    let self_exe = @fs.realpath("/proc/self/exe") catch { _ => "" }
    if self_exe.length() > 0 {
      match parent_path_for(self_exe, platform) {
        Some(parent) => return parent
        None => ()
      }
    }
  }
  let mut resolved = ""
  if is_absolute_path(program, platform) ||
    path_has_separator(program, platform) {
    resolved = resolve_path_for(cwd, program, platform)
  } else {
    match non_empty(get, "PATH") {
      Some(path) => {
        let sep = if platform == "windows" { ";" } else { ":" }
        for directory in path.split(sep) {
          let dir = directory.to_owned()
          if dir.length() == 0 {
            continue
          }
          let candidates : Array[String] = [
            join_path_for(dir, program, platform),
          ]
          if platform == "windows" && !program.to_lower().has_suffix(".exe") {
            candidates.push(join_path_for(dir, program + ".exe", platform))
          }
          for candidate in candidates {
            if is_executable_file(candidate) {
              resolved = resolve_path_for(cwd, candidate, platform)
              break
            }
          }
          if resolved.length() > 0 {
            break
          }
        }
      }
      None => ()
    }
    if resolved.length() == 0 {
      resolved = resolve_path_for(cwd, program, platform)
    }
  }
  match parent_path_for(resolved, platform) {
    Some(parent) => parent
    None => resolve_path_for(cwd, ".", platform)
  }
}

///|
/// Locate an executable by name: a path is checked as given; a bare name is looked up on
/// PATH and then beside the running binary. Windows also tries the usual executable
/// extensions. Returns the resolved absolute path. Setup uses this to turn a runtime name
/// into the command path it stores, and the browser opener uses it before spawning.
pub async fn find_command_path(
  name : String,
  cwd : String,
  exe_dir : String,
  get : (String) -> String?,
  platform : String,
) -> String? {
  let trimmed = name.trim().to_owned()
  if trimmed.length() == 0 {
    return None
  }
  if is_absolute_path(trimmed, platform) ||
    path_has_separator(trimmed, platform) {
    let resolved = resolve_path_for(cwd, trimmed, platform)
    if is_executable_file(resolved) {
      return Some(resolved)
    }
    return None
  }
  let suffixes : Array[String] = if platform == "windows" {
    ["", ".exe", ".cmd", ".bat"]
  } else {
    [""]
  }
  let directories : Array[String] = []
  match non_empty(get, "PATH") {
    Some(path) => {
      let sep = if platform == "windows" { ";" } else { ":" }
      for directory in path.split(sep) {
        let dir = directory.trim().to_owned()
        if dir.length() > 0 {
          directories.push(dir)
        }
      }
    }
    None => ()
  }
  if exe_dir.trim().length() > 0 {
    directories.push(exe_dir)
  }
  for directory in directories {
    for suffix in suffixes {
      let candidate = join_path_for(directory, trimmed + suffix, platform)
      let absolute = resolve_path_for(cwd, candidate, platform)
      if is_executable_file(absolute) {
        return Some(absolute)
      }
    }
  }
  None
}

///|
/// The current working directory as an absolute, symlink-free path (falling back to `.`
/// only when the platform cannot report it).
pub async fn current_working_dir() -> String {
  let platform = @launcher.host_platform()
  match @env.current_dir() {
    Some(dir) if dir.trim().length() > 0 => resolve_path_for(dir, ".", platform)
    _ => {
      let resolved = @fs.realpath(".") catch { _ => "" }
      if resolved.length() > 0 {
        resolved
      } else {
        "."
      }
    }
  }
}

///|
async fn dir_has_index(path : String, platform : String) -> Bool {
  let kind = @fs.kind(path) catch { _ => @fs.FileKind::Unknown }
  let is_dir = match kind {
    @fs.FileKind::Directory => true
    _ => false
  }
  if !is_dir {
    return false
  }
  let index = join_path_for(path, "index.html", platform)
  let index_kind = @fs.kind(index) catch { _ => @fs.FileKind::Unknown }
  match index_kind {
    @fs.FileKind::Regular => true
    _ => false
  }
}

///|
/// Find the built UI: explicit --ui-dist, else LIMES_UI_DIST (both must be valid and
/// never fall back), else build/ui relative to cwd, then dirs relative to the
/// executable. Requires a directory containing index.html; stores the absolute
/// realpath.
pub async fn discover_ui_dist(
  cwd : String,
  exe_dir : String,
  explicit : String?,
  env_ui : String?,
  platform : String,
) -> Result[String, String] {
  match explicit {
    Some(value) => {
      let resolved = resolve_path_for(cwd, value, platform)
      if dir_has_index(resolved, platform) {
        Ok(resolved)
      } else {
        Err(
          "--ui-dist \{@core.debug_quote(value)} is not a directory containing index.html (resolved \{resolved}); build the UI first: just ui",
        )
      }
    }
    None =>
      match env_ui {
        Some(value) =>
          if value.trim().length() == 0 {
            discover_ui_candidates(cwd, exe_dir, platform)
          } else {
            let resolved = resolve_path_for(
              cwd,
              value.trim().to_owned(),
              platform,
            )
            if dir_has_index(resolved, platform) {
              Ok(resolved)
            } else {
              Err(
                "LIMES_UI_DIST \{@core.debug_quote(value)} is not a directory containing index.html (resolved \{resolved}); build the UI first: just ui, or pass --ui-dist DIR",
              )
            }
          }
        None => discover_ui_candidates(cwd, exe_dir, platform)
      }
  }
}

///|
async fn discover_ui_candidates(
  cwd : String,
  exe_dir : String,
  platform : String,
) -> Result[String, String] {
  let candidates : Array[String] = [
    resolve_path_for(cwd, "build/ui", platform),
    resolve_path_for(exe_dir, "ui", platform),
    resolve_path_for(exe_dir, "../share/limes/ui", platform),
    resolve_path_for(exe_dir, "../ui", platform),
  ]
  for candidate in candidates {
    if dir_has_index(candidate, platform) {
      return Ok(@fs.realpath(candidate) catch { _ => candidate })
    }
  }
  let mut offered = ""
  for i in 0..<candidates.length() {
    if i > 0 {
      offered = offered + ", "
    }
    offered = offered + candidates[i]
  }
  Err(
    "no built UI found (looked for \{offered}); build it with: just ui, or pass --ui-dist DIR / set LIMES_UI_DIST",
  )
}

///|
/// Whether start should try to open the browser: --no-open or LIMES_NO_BROWSER=1
/// (also true/yes/on) disables it.
pub fn should_open_browser(no_open : Bool, env_value : String?) -> Bool {
  if no_open {
    return false
  }
  match env_value {
    Some(raw) =>
      match raw.trim().to_owned().to_lower() {
        "1" | "true" | "yes" | "on" => false
        _ => true
      }
    None => true
  }
}

///|
/// The best-effort browser opener for a platform. The URL is the only argument and
/// never contains the console token.
pub fn browser_command(
  platform : String,
  url : String,
) -> (String, Array[String]) {
  match platform {
    "macos" => ("open", [url])
    "windows" => ("cmd.exe", ["/C", "start", "", url])
    _ => ("xdg-open", [url])
  }
}
