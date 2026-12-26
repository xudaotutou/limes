///|
/// Git-imported skills (ADR 0035 §4).
///
/// A person imports skills from one Git repository (`https://`, `http://` or `file://`;
/// no SSH). The repository is cloned with the console's Git support (token rules in
/// `git.mbt`: `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE`, or the config-directory
/// `git.token`; the token is only ever in the short-lived `git` child environment, never
/// in argv, the DB or logs). Skill directories are discovered at the repository root
/// (`<repo>/SKILL.md`) and under `skills/*/` (`<repo>/skills/<dir>/SKILL.md`), validated
/// (`SKILL.md` frontmatter must carry a non-empty `name` and `description`), and copied
/// under `<home>/skills/<name>/` with a deterministic manifest digest over the sorted
/// files and the commit. A re-import replaces the same name; `skill_delete` removes the
/// directory (the caller deletes the DB row).
///
/// Limits and safety: names are safe lower-case path components, symlinks and special
/// files anywhere under a skill are refused, and per-file, total-byte and file-count
/// limits bound a hostile or accidental repository. The bytes are host-owned under
/// `<home>/skills/`; the local launcher mounts that directory read-only at `/skills` in
/// agent containers, and the host indexes it once per run.

///|
/// Directory under the console home holding imported skills.
pub let skills_dir_name : String = "skills"

///|
/// Frontmatter file that makes a directory a skill.
pub let skill_manifest_file : String = "SKILL.md"

///|
/// The only skill source kind in this iteration.
pub let skill_source_git : String = "git"

///|
/// Maximum UTF-8 byte length of a skill name.
pub let skill_max_name_bytes : Int32 = 64

///|
/// Maximum UTF-8 byte length of a skill description.
pub let skill_max_description_bytes : Int32 = 2000

///|
/// Maximum bytes in one skill file.
pub let skill_max_file_bytes : Int64 = 4194304L

///|
/// Maximum total bytes in one imported skill directory.
pub let skill_max_total_bytes : Int64 = 16777216L

///|
/// Maximum file count in one imported skill directory.
pub let skill_max_files : Int32 = 256

///|
/// Maximum description of one imported skill, as returned to the caller.
#derive(Eq, Debug)
pub(all) struct SkillImportResult {
  name : String
  description : String
  source_url : String
  /// The requested ref, or `""` when the default branch was cloned.
  source_ref : String
  /// The resolved 40 lower-case hex commit.
  commit : String
  /// SHA-256 over the sorted files (path + content hash) and the commit.
  manifest_sha256 : String
}

///|
/// A skill as parsed from its `SKILL.md` frontmatter.
#derive(Eq, Debug)
struct ParsedSkill {
  name : String
  description : String
}

///|
/// One regular file read from a candidate skill directory, with its relative path.
#derive(Eq, Debug)
struct SkillFile {
  rel : String
  bytes : Bytes
  sha256 : String
}

// --- names and paths ------------------------------------------------------------------

///|
/// Validate a skill name: `[a-z0-9][a-z0-9_-]*`, at most 64 bytes. The name is a single
/// path component under `<home>/skills/`, so this is both a path-safety rule and the
/// catalog/DB key rule.
pub fn validate_skill_name(name : String) -> Result[Unit, String] {
  let text = name
  if text.trim() != text {
    return Err(
      "invalid skill name \{debug_quote(text)}: a skill name must not have leading or trailing whitespace",
    )
  }
  if text.length() == 0 {
    return Err("a skill name must not be empty")
  }
  if @utf8.encode(text).length() > skill_max_name_bytes {
    return Err(
      "skill name \{debug_quote(text)} is too long: at most \{skill_max_name_bytes} bytes",
    )
  }
  let chars = text.to_array()
  for i in 0..<chars.length() {
    let c = chars[i]
    let lower = c >= 'a' && c <= 'z'
    let digit = c >= '0' && c <= '9'
    let hyphen = c == '-'
    let underscore = c == '_'
    let allowed = if i == 0 {
      lower || digit
    } else {
      lower || digit || hyphen || underscore
    }
    if !allowed {
      return Err(
        "invalid skill name \{debug_quote(text)}: use lower-case ASCII letters, digits, `-` and `_`, starting with a letter or digit (at most \{skill_max_name_bytes} bytes)",
      )
    }
  }
  Ok(())
}

///|
/// `<home>/skills`, the root of all imported skill directories.
pub fn skills_dir(home : String) -> String {
  join_path(home, skills_dir_name)
}

///|
/// `<home>/skills/<name>` for a validated name.
pub fn skill_dir(home : String, name : String) -> Result[String, String] {
  match validate_skill_name(name) {
    Ok(_) => Ok(join_path(skills_dir(home), name))
    Err(error) => Err(error)
  }
}

///|
/// Create `<home>/skills` (0755, readable by the agent container's user) when missing and
/// refuse a symlink or non-directory there. Returns the path.
async fn ensure_skills_root(home : String) -> Result[String, String] {
  let root = skills_dir(home)
  let kind = @fs.kind(root, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  match kind {
    Directory => ()
    SymLink =>
      return Err(
        "refusing to use the skills directory \{debug_quote(root)}: it is a symlink, not a directory",
      )
    Unknown =>
      @fs.mkdir(root, permission=0o755, recursive=true, allow_existing=true) catch {
        error =>
          return Err(
            "could not create the skills directory \{debug_quote(root)}: \{error.to_string()}",
          )
      }
    _ =>
      return Err(
        "refusing to use the skills directory \{debug_quote(root)}: it exists but is not a directory",
      )
  }
  @fs.chmod(root, 0o755) catch {
    _ => ()
  }
  Ok(root)
}

// --- frontmatter ----------------------------------------------------------------------

///|
fn strip_line_ending(line : String) -> String {
  match line.strip_suffix("\r") {
    Some(value) => value.to_owned()
    None => line
  }
}

///|
fn is_block_scalar(value : String) -> Bool {
  value == "|" ||
  value == ">" ||
  value == "|-" ||
  value == ">-" ||
  value == "|+" ||
  value == ">+"
}

///|
fn unquote_scalar(value : String) -> String {
  let chars = value.to_array()
  if chars.length() >= 2 {
    let first = chars[0]
    let last = chars[chars.length() - 1]
    if (first == '"' && last == '"') || (first == '\'' && last == '\'') {
      return value[1:value.length() - 1].to_owned()
    }
  }
  value
}

///|
/// Parse the leading `---` frontmatter block for `name` and `description`. Not YAML: only
/// those two keys are read, the first value wins, quoted scalars are unquoted and `|`/`>`
/// block scalars are folded like the host's index reader. Both fields are required for an
/// imported skill and must be non-empty.
fn parse_skill_frontmatter(text : String) -> Result[ParsedSkill, String] {
  let raw_lines = text.split("\n").to_array()
  let lines : Array[String] = []
  for line in raw_lines {
    lines.push(strip_line_ending(line.to_owned()))
  }
  if lines.length() == 0 || lines[0].trim() != "---" {
    return Err(
      "SKILL.md has no frontmatter block (expected a leading `---` line)",
    )
  }
  let mut name : String? = None
  let mut description : String? = None
  let mut i = 1
  while i < lines.length() {
    let line = lines[i]
    if line.trim() == "---" {
      break
    }
    if line.trim().length() == 0 {
      i += 1
      continue
    }
    let (key_raw, rest_raw) = match line.split_once(":") {
      Some(pair) => pair
      None => {
        i += 1
        continue
      }
    }
    let key = ascii_lower(key_raw.to_owned().trim().to_owned())
    let mut value = rest_raw.to_owned().trim().to_owned()
    if is_block_scalar(value) {
      let folded = value.has_prefix(">")
      let parts : Array[String] = []
      i += 1
      while i < lines.length() && lines[i].trim() != "---" {
        let body = lines[i]
        let body_trimmed = body.trim()
        if body_trimmed.length() > 0 &&
          !(body.has_prefix(" ") || body.has_prefix("\t")) {
          break
        }
        parts.push(body_trimmed.to_owned())
        i += 1
      }
      value = if folded {
        parts.join(" ").trim().to_owned()
      } else {
        parts.join("\n").trim().to_owned()
      }
    } else {
      value = unquote_scalar(value)
      i += 1
    }
    if key == "name" && name is None {
      name = Some(value)
    } else if key == "description" && description is None {
      description = Some(value)
    }
  }
  let name_value = match name {
    Some(value) => value.trim().to_owned()
    None => ""
  }
  let desc_value = match description {
    Some(value) => value.trim().to_owned()
    None => ""
  }
  if name_value.length() == 0 {
    return Err("SKILL.md frontmatter is missing a non-empty `name`")
  }
  if desc_value.length() == 0 {
    return Err("SKILL.md frontmatter is missing a non-empty `description`")
  }
  if @utf8.encode(desc_value).length() > skill_max_description_bytes {
    return Err(
      "SKILL.md frontmatter `description` is too long: at most \{skill_max_description_bytes} bytes",
    )
  }
  match validate_skill_name(name_value) {
    Ok(_) => ()
    Err(error) => return Err("SKILL.md frontmatter: \{error}")
  }
  Ok(ParsedSkill::{ name: name_value, description: desc_value, })
}

// --- discovery and reading ------------------------------------------------------------

///|
async fn read_skill_file_text(path : String) -> Result[String, String] {
  let kind = @fs.kind(path, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  match kind {
    Regular => ()
    SymLink =>
      return Err(
        "\{debug_quote(path)} is a symlink; symlinks are not allowed in imported skills",
      )
    Unknown => return Err("\{debug_quote(path)} is missing or unreadable")
    _ => return Err("\{debug_quote(path)} is not a regular file")
  }
  let size = @fs.file_size(path) catch {
    error =>
      return Err("could not inspect \{debug_quote(path)}: \{error.to_string()}")
  }
  if size > skill_max_file_bytes {
    return Err(
      "\{debug_quote(path)} is \{size} bytes; the per-file limit is \{skill_max_file_bytes} bytes",
    )
  }
  let text = @fs.read_text(path) catch {
    error =>
      return Err("could not read \{debug_quote(path)}: \{error.to_string()}")
  }
  Ok(text)
}

///|
async fn discover_skill_dirs(repo : String) -> Result[Array[String], String] {
  let candidates : Array[String] = []
  let root_manifest = join_path(repo, skill_manifest_file)
  let root_kind = @fs.kind(root_manifest, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  if root_kind is Regular {
    candidates.push(repo)
  } else if root_kind is SymLink {
    return Err(
      "\{debug_quote(root_manifest)} is a symlink; symlinks are not allowed in imported skills",
    )
  }
  let skills_root = join_path(repo, "skills")
  let skills_kind = @fs.kind(skills_root, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  if skills_kind is Directory {
    let names = @fs.readdir(skills_root, sort=true) catch {
      error =>
        return Err(
          "could not read \{debug_quote(skills_root)}: \{error.to_string()}",
        )
    }
    for name in names {
      let dir = join_path(skills_root, name)
      let kind = @fs.kind(dir, follow_symlink=false) catch {
        _ => @fs.FileKind::Unknown
      }
      if kind is Directory {
        let manifest = join_path(dir, skill_manifest_file)
        let manifest_kind = @fs.kind(manifest, follow_symlink=false) catch {
          _ => @fs.FileKind::Unknown
        }
        if manifest_kind is Regular {
          candidates.push(dir)
        } else if manifest_kind is SymLink {
          return Err(
            "\{debug_quote(manifest)} is a symlink; symlinks are not allowed in imported skills",
          )
        }
      } else if kind is SymLink {
        return Err(
          "\{debug_quote(dir)} is a symlink; symlinks are not allowed in imported skills",
        )
      }
    }
  } else if skills_kind is SymLink {
    return Err(
      "\{debug_quote(skills_root)} is a symlink; symlinks are not allowed in imported skills",
    )
  }
  Ok(candidates)
}

///|
/// Read every file under a candidate skill directory into memory, refusing symlinks,
/// special files and any limit overrun. `.git` directories are skipped.
async fn collect_skill_files(
  skill_name : String,
  dir_abs : String,
  dir_rel : String,
  files : Array[SkillFile],
  total_bytes : Array[Int64],
) -> Result[Unit, String] {
  let names = @fs.readdir(dir_abs, sort=true) catch {
    error =>
      return Err(
        "could not read skill directory \{debug_quote(dir_abs)}: \{error.to_string()}",
      )
  }
  for name in names {
    let rel = if dir_rel.length() == 0 { name } else { dir_rel + "/" + name }
    let abs = join_path(dir_abs, name)
    let kind = @fs.kind(abs, follow_symlink=false) catch {
      _ => @fs.FileKind::Unknown
    }
    match kind {
      Directory =>
        if name == ".git" {
          continue
        } else {
          match collect_skill_files(skill_name, abs, rel, files, total_bytes) {
            Ok(_) => ()
            Err(error) => return Err(error)
          }
        }
      Regular => {
        if files.length() >= skill_max_files {
          return Err(
            "skill \{debug_quote(skill_name)} has more than \{skill_max_files} files (limit exceeded at \{debug_quote(rel)})",
          )
        }
        let size = @fs.file_size(abs) catch {
          error =>
            return Err(
              "could not inspect \{debug_quote(rel)}: \{error.to_string()}",
            )
        }
        if size > skill_max_file_bytes {
          return Err(
            "skill \{debug_quote(skill_name)}: file \{debug_quote(rel)} is \{size} bytes; the per-file limit is \{skill_max_file_bytes} bytes",
          )
        }
        let next_total = total_bytes[0] + size
        if next_total > skill_max_total_bytes {
          return Err(
            "skill \{debug_quote(skill_name)} is larger than the \{skill_max_total_bytes}-byte total limit (at \{debug_quote(rel)})",
          )
        }
        let bytes = @fs.read_binary(abs) catch {
          error =>
            return Err(
              "could not read skill file \{debug_quote(rel)}: \{error.to_string()}",
            )
        }
        if bytes.length().to_int64() > skill_max_file_bytes {
          return Err(
            "skill \{debug_quote(skill_name)}: file \{debug_quote(rel)} exceeds the per-file limit of \{skill_max_file_bytes} bytes",
          )
        }
        total_bytes[0] = next_total
        files.push(SkillFile::{ rel, bytes, sha256: sha256_hex(bytes), })
      }
      SymLink =>
        return Err(
          "skill \{debug_quote(skill_name)} contains a symlink at \{debug_quote(rel)}; symlinks are not allowed in imported skills",
        )
      _ =>
        return Err(
          "skill \{debug_quote(skill_name)} contains a special file at \{debug_quote(rel)}; only regular files and directories are allowed",
        )
    }
  }
  Ok(())
}

///|
/// The deterministic manifest digest: SHA-256 over `commit <40-hex>\n` followed by one
/// `file <relpath> <sha256>\n` line per regular file, sorted by UTF-8 byte order of the
/// relative path. A changed commit, file path, file content or file set changes the digest.
pub fn skill_manifest_sha256(
  commit : String,
  relpaths : Array[String],
  hashes : Array[String],
) -> String {
  let order : Array[Int32] = []
  for i in 0..<relpaths.length() {
    order.push(i)
  }
  // Insertion sort by UTF-8 byte order of the relative path: deterministic and N is small.
  let mut i = 1
  while i < order.length() {
    let current = order[i]
    let mut j = i - 1
    while j >= 0 && compare_utf8(relpaths[order[j]], relpaths[current]) > 0 {
      order[j + 1] = order[j]
      j -= 1
    }
    order[j + 1] = current
    i += 1
  }
  let buf = StringBuilder()
  buf.write_string("commit ")
  buf.write_string(commit)
  buf.write_char('\n')
  for index in order {
    buf.write_string("file ")
    buf.write_string(relpaths[index])
    buf.write_char(' ')
    buf.write_string(hashes[index])
    buf.write_char('\n')
  }
  sha256_hex(@utf8.encode(buf.to_string()))
}

///|
async fn stage_skill(
  skills_root : String,
  name : String,
  files : Array[SkillFile],
) -> Result[String, String] {
  let stage = join_path(skills_root, ".stage-" + name + "-" + random_hex(8))
  @fs.mkdir(stage, permission=0o755, recursive=true, allow_existing=false) catch {
    error =>
      return Err(
        "could not create the skill staging directory \{debug_quote(stage)}: \{error.to_string()}",
      )
  }
  for file in files {
    let target = join_path(stage, file.rel)
    let parent = match path_parent(target, host_platform()) {
      Some(dir) => dir
      None => stage
    }
    @fs.mkdir(parent, permission=0o755, recursive=true, allow_existing=true) catch {
      error => {
        let _ = @fs.remove(stage, recursive=true, allow_missing=true)
        return Err(
          "could not create skill directory \{debug_quote(parent)}: \{error.to_string()}",
        )
      }
    }
    @fs.write_binary(
      target,
      file.bytes,
      create_mode=CreateOrTruncate,
      permission=0o644,
    ) catch {
      error => {
        let _ = @fs.remove(stage, recursive=true, allow_missing=true)
        return Err(
          "could not write skill file \{debug_quote(file.rel)}: \{error.to_string()}",
        )
      }
    }
    @fs.chmod(target, 0o644) catch {
      _ => ()
    }
  }
  // The directory itself must be readable by the agent container's user (the bind is
  // read-only in the agent; a different uid reads it).
  @fs.chmod(stage, 0o755) catch {
    _ => ()
  }
  Ok(stage)
}

///|
/// Remove every staged skill directory (a failed import must not leave `.stage-*` dirs that
/// a host scan could mistake for skills; the host also skips dot directories).
async fn cleanup_skill_stages(
  staged : Array[(ParsedSkill, String, String)],
) -> Unit {
  for item in staged {
    // `staged` entries are (parsed skill, stage path, manifest sha): the stage is field 1.
    let _ = @fs.remove(item.1, recursive=true, allow_missing=true)
  }
}

// --- clone ----------------------------------------------------------------------------

///|
async fn clone_repository(
  url : String,
  ref : String?,
  token : String?,
  username : String,
  destination : String,
  timeout_ms : Int32,
) -> Result[String, String] {
  let checkout_ref = match ref {
    Some(value) if is_git_commit_ref(value) => Some(value)
    _ => None
  }
  let clone_args : Array[String] = if checkout_ref is Some(_) {
    ["clone", "--no-checkout", "--", url, destination]
  } else {
    let args : Array[String] = ["clone", "--depth", "1"]
    match ref {
      Some(value) => {
        args.push("--branch")
        args.push(value)
      }
      None => ()
    }
    args.push("--")
    args.push(url)
    args.push(destination)
    args
  }
  let cloned = match run_git(clone_args, token, username, timeout_ms) {
    Ok(output) => output
    Err(error) =>
      return Err(
        "could not clone repository " +
        debug_quote(url) +
        ": " +
        redact_git_secret(error, token),
      )
  }
  if cloned.exit_code != 0 {
    return Err(
      "could not clone repository " +
      debug_quote(url) +
      ": " +
      git_failure_detail(cloned, token),
    )
  }
  match checkout_ref {
    Some(ref_value) => {
      let checked_out = match
        run_git(
          ["-C", destination, "checkout", "--detach", ref_value],
          token,
          username,
          timeout_ms,
        ) {
        Ok(output) => output
        Err(error) =>
          return Err(
            "could not check out repository ref " +
            debug_quote(ref_value) +
            ": " +
            redact_git_secret(error, token),
          )
      }
      if checked_out.exit_code != 0 {
        return Err(
          "could not check out repository ref " +
          debug_quote(ref_value) +
          ": " +
          git_failure_detail(checked_out, token),
        )
      }
    }
    None => ()
  }
  let rev = match
    run_git(
      ["-C", destination, "rev-parse", "HEAD"],
      token,
      username,
      timeout_ms,
    ) {
    Ok(output) => output
    Err(error) =>
      return Err(
        "could not resolve the repository commit: " +
        redact_git_secret(error, token),
      )
  }
  if rev.exit_code != 0 {
    return Err(
      "could not resolve the repository commit: " +
      git_failure_detail(rev, token),
    )
  }
  let commit = redact_git_secret(rev.stdout, token).trim().to_owned()
  if !is_git_commit_sha(commit) {
    return Err(
      "could not resolve the repository commit: git reported " +
      debug_quote(commit) +
      ", expected 40 lower-case hex characters",
    )
  }
  Ok(commit)
}

// --- public import / delete -----------------------------------------------------------

///|
/// Import every skill from one Git repository into `<home>/skills/<name>/` and upsert
/// their `skills` DB rows. `url` must be `https://`, `http://` or `file://` (no SSH, no
/// embedded credentials); `ref` is an optional branch, tag or commit; `name` selects one
/// skill by its frontmatter name when the repository holds several. A re-import replaces
/// the same name. Nothing is left behind on failure: the clone, staging directories and
/// any newly placed directory are removed before returning `Err`.
pub async fn import_skill_repo(
  home : String,
  url : String,
  ref : String?,
  name : String?,
) -> Result[Array[SkillImportResult], String] {
  let clean_url = match validate_git_url(url) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let requested_ref = match ref {
    Some(value) =>
      match validate_git_ref(value) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    None => None
  }
  let requested_name = match name {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      if trimmed.length() == 0 {
        None
      } else {
        match validate_skill_name(trimmed) {
          Ok(_) => Some(trimmed)
          Err(error) => return Err(error)
        }
      }
    }
    None => None
  }
  let skills_root = match ensure_skills_root(home) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let token = match resolve_git_token() {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let username = resolve_git_username()
  match ensure_git_available() {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let clone = join_path(skills_root, ".clone-" + random_hex(8))
  let commit = match
    clone_repository(
      clean_url, requested_ref, token, username, clone, git_timeout_ms,
    ) {
    Ok(value) => value
    Err(error) => {
      let _ = @fs.remove(clone, recursive=true, allow_missing=true)
      return Err(error)
    }
  }
  // `import_from_clone` expects the repository at `skills_root`-relative candidate paths:
  // discover skill directories directly in the clone, then stage under `skills_root`.
  let outcome = import_from_clone_root(
    home, skills_root, clone, clean_url, requested_ref, requested_name, commit,
  )
  @fs.remove(clone, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  outcome
}

///|
/// The clone-root variant of the import: candidates are discovered under `repo_root`,
/// while staging, placement and DB rows use `skills_root`. Kept separate so the clone is
/// always removed after the work, whether it succeeded or not.
async fn import_from_clone_root(
  home : String,
  skills_root : String,
  repo_root : String,
  clean_url : String,
  requested_ref : String?,
  requested_name : String?,
  commit : String,
) -> Result[Array[SkillImportResult], String] {
  let candidates = match discover_skill_dirs(repo_root) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let parsed : Array[ParsedSkill] = []
  for dir in candidates {
    let manifest = join_path(dir, skill_manifest_file)
    let text = match read_skill_file_text(manifest) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    let skill = match parse_skill_frontmatter(text) {
      Ok(value) => value
      Err(error) =>
        return Err("invalid skill at \{debug_quote(manifest)}: \{error}")
    }
    parsed.push(skill)
  }
  let selected : Array[(String, ParsedSkill)] = []
  let seen : Map[String, Bool] = Map([])
  for index in 0..<candidates.length() {
    let skill_parsed = parsed[index]
    if seen.get(skill_parsed.name) == Some(true) {
      return Err(
        "duplicate skill name \{debug_quote(skill_parsed.name)} in the repository; skill names must be unique",
      )
    }
    seen.set(skill_parsed.name, true)
    selected.push((candidates[index], skill_parsed))
  }
  let chosen : Array[(String, ParsedSkill)] = []
  match requested_name {
    Some(raw_name) => {
      let wanted = raw_name.trim().to_owned()
      for pair in selected {
        if pair.1.name == wanted {
          chosen.push(pair)
        }
      }
      if chosen.length() == 0 {
        let available : Array[String] = []
        for pair in selected {
          available.push(pair.1.name)
        }
        let listing = if available.length() == 0 {
          "(none)"
        } else {
          available.join(", ")
        }
        return Err(
          "the repository has no skill named \{debug_quote(wanted)}; available skills: \{listing}",
        )
      }
    }
    None =>
      for pair in selected {
        chosen.push(pair)
      }
  }
  if chosen.length() == 0 {
    return Err(
      "no skill found in \{debug_quote(clean_url)}: expected SKILL.md at the repository root or under skills/<name>/SKILL.md",
    )
  }
  let staged : Array[(ParsedSkill, String, String)] = []
  for pair in chosen {
    let (dir, skill_parsed) = pair
    let files : Array[SkillFile] = []
    let total : Array[Int64] = [0L]
    match collect_skill_files(skill_parsed.name, dir, "", files, total) {
      Ok(_) => ()
      Err(error) => {
        for item in staged {
          let _ = @fs.remove(item.1, recursive=true, allow_missing=true)
        }
        return Err(error)
      }
    }
    let relpaths : Array[String] = []
    let hashes : Array[String] = []
    for file in files {
      relpaths.push(file.rel)
      hashes.push(file.sha256)
    }
    let manifest_sha = skill_manifest_sha256(commit, relpaths, hashes)
    let stage = match stage_skill(skills_root, skill_parsed.name, files) {
      Ok(value) => value
      Err(error) => {
        for item in staged {
          let _ = @fs.remove(item.1, recursive=true, allow_missing=true)
        }
        return Err(error)
      }
    }
    staged.push((skill_parsed, stage, manifest_sha))
  }
  // Preflight every target before touching any existing skill: a symlink or non-directory
  // at one target (enabled or disabled) must fail the whole import with no earlier skill
  // replaced and no staged directory left behind. Both locations existing at once is an
  // inconsistent store state; refuse rather than guess which one is real.
  for item in staged {
    let name = item.0.name
    let enabled_target = join_path(skills_root, name)
    let disabled_target = disabled_skill_path(skills_root, name)
    let mut dirs = 0
    for target in [enabled_target, disabled_target] {
      let target_kind = @fs.kind(target, follow_symlink=false) catch {
        _ => @fs.FileKind::Unknown
      }
      match target_kind {
        Unknown => ()
        Directory => dirs += 1
        SymLink => {
          cleanup_skill_stages(staged)
          return Err(
            "refusing to replace \{debug_quote(target)}: it is a symlink, not a skill directory",
          )
        }
        _ => {
          cleanup_skill_stages(staged)
          return Err(
            "refusing to replace \{debug_quote(target)}: it exists but is not a directory",
          )
        }
      }
    }
    if dirs > 1 {
      cleanup_skill_stages(staged)
      return Err(
        "refusing to replace skill \{debug_quote(name)}: both the enabled and disabled skill directories exist; resolve the duplicate under <home>/skills first",
      )
    }
  }
  place_staged_skills(
    home, skills_root, staged, clean_url, requested_ref, commit,
  )
}

///|
/// `<home>/skills/.disabled-<name>`: where a disabled skill's bytes live. The leading dot is
/// skipped by the host's `discover` scan and by every session mount view, so a disabled
/// skill is not delivered; enabling moves it back to `<home>/skills/<name>`.
fn disabled_skill_path(skills_root : String, name : String) -> String {
  join_path(skills_root, ".disabled-" + name)
}

///|
/// One planned/attempted skill placement, kept so a later failure can restore the previous
/// directory and DB row exactly (including a previously disabled skill).
priv struct SkillPlacement {
  name : String
  target : String
  original : String
  backup : String?
  prior : @repo.SkillRecord?
  mut placed : Bool
  mut row_written : Bool
}

///|
/// Undo the placements recorded so far (reverse order), then remove every remaining staged
/// directory. Best effort: the caller is already returning the original failure; a failed
/// restore is reported on stderr and never hides that error.
async fn rollback_skill_placements(
  home : String,
  staged : Array[(ParsedSkill, String, String)],
  placements : Array[SkillPlacement],
) -> Unit {
  let mut i = placements.length() - 1
  while i >= 0 {
    let placement = placements[i]
    if placement.placed {
      @fs.remove(placement.target, recursive=true, allow_missing=true) catch {
        error =>
          eprintln(
            "limes-console: warning: could not remove the rolled-back skill directory \{debug_quote(placement.target)}: \{error.to_string()}",
          )
      }
    }
    match placement.backup {
      Some(backup) =>
        @fs.rename(backup, placement.original, replace=true) catch {
          error =>
            eprintln(
              "limes-console: warning: could not restore the previous skill directory \{debug_quote(placement.original)}: \{error.to_string()}",
            )
        }
      None => ()
    }
    if placement.row_written {
      match placement.prior {
        Some(row) =>
          match @repo.upsert_skill(home, row) {
            Ok(_) => ()
            Err(error) =>
              eprintln(
                "limes-console: warning: could not restore the previous skill record \{debug_quote(placement.name)}: \{error}",
              )
          }
        None =>
          match @repo.delete_skill(home, placement.name) {
            Ok(_) => ()
            Err(error) =>
              eprintln(
                "limes-console: warning: could not remove the rolled-back skill record \{debug_quote(placement.name)}: \{error}",
              )
          }
      }
    }
    i -= 1
  }
  cleanup_skill_stages(staged)
}

///|
/// Place every staged skill into `<home>/skills/<name>/`, backing up an existing directory
/// first and upserting the DB row, so a failure at any skill (including the DB write) rolls
/// back every earlier skill in this import and restores any previously enabled/disabled
/// directory and row. On success the backups are removed and the results are sorted by name.
async fn place_staged_skills(
  home : String,
  skills_root : String,
  staged : Array[(ParsedSkill, String, String)],
  clean_url : String,
  requested_ref : String?,
  commit : String,
) -> Result[Array[SkillImportResult], String] {
  let results : Array[SkillImportResult] = []
  let placements : Array[SkillPlacement] = []
  let now = now_seconds()
  for item in staged {
    let (skill_parsed, stage, manifest_sha) = item
    let target = join_path(skills_root, skill_parsed.name)
    let disabled = disabled_skill_path(skills_root, skill_parsed.name)
    let prior = match @repo.get_skill(home, skill_parsed.name) {
      Ok(value) => value
      Err(error) => {
        rollback_skill_placements(home, staged, placements)
        return Err(
          "could not read the existing skill record \{debug_quote(skill_parsed.name)}: \{error}",
        )
      }
    }
    let enabled_kind = @fs.kind(target, follow_symlink=false) catch {
      _ => @fs.FileKind::Unknown
    }
    let disabled_kind = @fs.kind(disabled, follow_symlink=false) catch {
      _ => @fs.FileKind::Unknown
    }
    let original = match (enabled_kind, disabled_kind) {
      (Directory, _) => target
      (_, Directory) => disabled
      _ => target
    }
    let mut backup : String? = None
    match (enabled_kind, disabled_kind) {
      (Unknown, Unknown) => ()
      (Directory, _) | (_, Directory) => {
        let backup_path = join_path(
          skills_root,
          ".rollback-" + skill_parsed.name + "-" + random_hex(8),
        )
        @fs.rename(original, backup_path, replace=true) catch {
          error => {
            rollback_skill_placements(home, staged, placements)
            return Err(
              "could not replace the existing skill directory \{debug_quote(original)}: \{error.to_string()}",
            )
          }
        }
        backup = Some(backup_path)
      }
      _ => {
        rollback_skill_placements(home, staged, placements)
        return Err(
          "refusing to replace \{debug_quote(original)}: the existing path is not a skill directory",
        )
      }
    }
    placements.push({
      name: skill_parsed.name,
      target,
      original,
      backup,
      prior,
      placed: false,
      row_written: false,
    })
    @fs.rename(stage, target, replace=true) catch {
      error => {
        rollback_skill_placements(home, staged, placements)
        return Err(
          "could not place the skill directory \{debug_quote(target)}: \{error.to_string()}",
        )
      }
    }
    placements[placements.length() - 1].placed = true
    let row : @repo.SkillRecord = {
      name: skill_parsed.name,
      description: skill_parsed.description,
      source: skill_source_git,
      source_url: clean_url,
      source_ref: requested_ref,
      commit,
      manifest_sha256: manifest_sha,
      enabled: true,
      created_at: now,
      updated_at: now,
    }
    match @repo.upsert_skill(home, row) {
      Ok(_) => placements[placements.length() - 1].row_written = true
      Err(error) => {
        rollback_skill_placements(home, staged, placements)
        return Err(
          "could not record the imported skill \{debug_quote(skill_parsed.name)}: \{error}",
        )
      }
    }
    results.push(SkillImportResult::{
      name: skill_parsed.name,
      description: skill_parsed.description,
      source_url: clean_url,
      source_ref: match requested_ref {
        Some(value) => value
        None => ""
      },
      commit,
      manifest_sha256: manifest_sha,
    })
  }
  // Everything was placed and recorded: the pre-import copies are no longer needed.
  for placement in placements {
    match placement.backup {
      Some(backup) =>
        @fs.remove(backup, recursive=true, allow_missing=true) catch {
          error =>
            eprintln(
              "limes-console: warning: could not remove the pre-import skill backup \{debug_quote(backup)}: \{error.to_string()}",
            )
        }
      None => ()
    }
  }
  let mut i = 1
  while i < results.length() {
    let current = results[i]
    let mut j = i - 1
    while j >= 0 && compare_utf8(results[j].name, current.name) > 0 {
      results[j + 1] = results[j]
      j -= 1
    }
    results[j + 1] = current
    i += 1
  }
  Ok(results)
}

///|
/// Enable or disable one imported skill. Disabling moves `<home>/skills/<name>` to the hidden
/// `.disabled-<name>` directory the host scan skips; enabling moves it back. The DB row is
/// updated only after a successful rename and the rename is undone if the DB write fails.
/// Re-importing a skill always replaces it in the enabled location (a previously disabled
/// directory is backed up and replaced), and the service code reads `enabled` from the row.
pub async fn skill_set_enabled(
  home : String,
  name : String,
  enabled : Bool,
) -> Result[Unit, String] {
  let enabled_dir = match skill_dir(home, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let skills_root = skills_dir(home)
  let disabled_dir = disabled_skill_path(skills_root, name)
  let row = match @repo.get_skill(home, name) {
    Ok(Some(value)) => value
    Ok(None) => return Err("no skill named " + debug_quote(name))
    Err(error) => return Err("could not read the skill record: " + error)
  }
  let (from, to) = if enabled {
    (disabled_dir, enabled_dir)
  } else {
    (enabled_dir, disabled_dir)
  }
  let destination_kind = @fs.kind(to, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  if row.enabled == enabled {
    // Already in the requested state: still verify the bytes are where the row says they
    // are, so a missing directory is reported instead of silently "succeeding".
    match destination_kind {
      Directory => return Ok(())
      _ =>
        return Err(
          "the skill directory for \{debug_quote(name)} is missing or not a directory; re-import the skill",
        )
    }
  }
  let source_kind = @fs.kind(from, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  match source_kind {
    Directory => ()
    SymLink =>
      return Err(
        "refusing to move skill \{debug_quote(name)}: its directory is a symlink",
      )
    _ =>
      return Err(
        "the skill directory for \{debug_quote(name)} is missing; re-import the skill before changing its enabled state",
      )
  }
  match destination_kind {
    Unknown => ()
    _ =>
      return Err(
        "cannot change skill \{debug_quote(name)}: the destination path already exists; resolve the duplicate under <home>/skills first",
      )
  }
  @fs.rename(from, to, replace=true) catch {
    error =>
      return Err(
        "could not move the skill directory for \{debug_quote(name)}: \{error.to_string()}",
      )
  }
  let updated : @repo.SkillRecord = {
    ..row,
    enabled,
    updated_at: now_seconds(),
  }
  match @repo.upsert_skill(home, updated) {
    Ok(_) => Ok(())
    Err(error) => {
      let _ = @fs.rename(to, from, replace=true) catch { _ => () }
      Err("could not update the skill record: " + error)
    }
  }
}

///|
/// Delete one imported skill's directory and DB row. The directories (enabled and disabled)
/// are first renamed to hidden `.deleting-*` staging paths, then the DB row is deleted, and
/// only then are the staged directories removed: a DB failure restores the directories, so a
/// failed delete leaves the skill intact; a successful delete never leaves a row whose bytes
/// are gone. A symlink at a target is removed itself (never followed), and a validated name
/// cannot escape the skills root.
pub async fn skill_delete(home : String, name : String) -> Result[Unit, String] {
  let target = match skill_dir(home, name) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let skills_root = skills_dir(home)
  let disabled = disabled_skill_path(skills_root, name)
  let staged : Array[(String, String)] = []
  for original in [target, disabled] {
    let kind = @fs.kind(original, follow_symlink=false) catch {
      _ => @fs.FileKind::Unknown
    }
    match kind {
      Unknown => ()
      SymLink =>
        // A symlink is never a valid skill directory; unlink the link itself (never follow).
        @fs.remove(original, recursive=false, allow_missing=true) catch {
          error => {
            restore_staged_skill_deletes(staged)
            return Err(
              "could not remove the skill symlink \{debug_quote(original)}: \{error.to_string()}",
            )
          }
        }
      _ => {
        let stage = join_path(
          skills_root,
          ".deleting-" + name + "-" + random_hex(8),
        )
        @fs.rename(original, stage, replace=true) catch {
          error => {
            restore_staged_skill_deletes(staged)
            return Err(
              "could not stage the skill directory \{debug_quote(original)} for deletion: \{error.to_string()}",
            )
          }
        }
        staged.push((original, stage))
      }
    }
  }
  match @repo.delete_skill(home, name) {
    Ok(_) => ()
    Err(error) => {
      restore_staged_skill_deletes(staged)
      return Err("could not delete the skill record: " + error)
    }
  }
  for pair in staged {
    let stage = pair.1
    @fs.remove(stage, recursive=true, allow_missing=true) catch {
      error =>
        eprintln(
          "limes-console: warning: deleted skill \{debug_quote(name)} but could not remove its staged directory \{debug_quote(stage)}: \{error.to_string()}",
        )
    }
  }
  Ok(())
}

///|
/// Undo the `.deleting-*` renames after a failed skill delete (reverse order; best effort).
async fn restore_staged_skill_deletes(staged : Array[(String, String)]) -> Unit {
  let mut i = staged.length() - 1
  while i >= 0 {
    let original = staged[i].0
    let stage = staged[i].1
    @fs.rename(stage, original, replace=true) catch {
      error =>
        eprintln(
          "limes-console: warning: could not restore the skill directory \{debug_quote(original)} after a failed delete: \{error.to_string()}",
        )
    }
    i -= 1
  }
}
