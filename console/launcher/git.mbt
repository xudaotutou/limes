///|
/// Git repository sources, Projects, patch/push support (P1b).
///
/// The console image carries `git` as a control-plane dependency; clone and push run here
/// in the console process (never in the agent container and never as a model tool). Only
/// `https://`, `http://` and `file://` remotes are supported (no SSH keys in the image).
/// A token is resolved from a console-side secret (`LIMES_GIT_TOKEN`,
/// `LIMES_GIT_TOKEN_FILE`, or the config-directory `git.token` — found beside the console
/// secrets dir, in `LIMES_CONSOLE_CONFIG_DIR`, or as a legacy `LIMES_PROVIDER_KEY_FILE`
/// sibling) and is
/// placed only in the short-lived `git` child environment, never in argv, the DB, sources,
/// launch records, responses or logs; all outputs are redacted. `filtered_env()` excludes
/// the token variables so neither the agent nor the gateway container inherits them.
///
/// A repository session uses `file_sessions.mode = "repo"` with exactly one git `sources`
/// row (url/ref/commit), replaces the seed at `<home>/workspaces/<session>` with the
/// cloned repository (`.git` included), and optionally writes operator project
/// instructions to the human channel at `<home>/human/<session>/project.md`.
///
/// Pushing is a person action on a finished session: it commits any uncommitted changes
/// in the ephemeral working copy (`Limes <agent@localhost>`, `limes: session <id>`) and
/// pushes `HEAD:refs/heads/<branch>` without force. It never rewrites `workspace.diff`,
/// the seed or the human channel.

///|
/// Environment variable carrying a git token directly (highest priority).
pub let git_token_var : String = "LIMES_GIT_TOKEN"

///|
/// Environment variable naming a file that holds a git token.
pub let git_token_file_var : String = "LIMES_GIT_TOKEN_FILE"

///|
/// Environment variable overriding the git token username.
pub let git_username_var : String = "LIMES_GIT_USERNAME"

///|
/// Default git token username (GitHub-style; override for GitLab `oauth2`, etc.).
pub let git_username_default : String = "x-access-token"

///|
/// Timeout for each `git` invocation (clone, checkout, rev-parse, add, commit, push).
pub let git_timeout_ms : Int32 = 120000

///|
/// Error when the console image does not carry `git`.
pub let git_not_available_message : String = "git is not available in this console image; repository sources need git"

///|
/// The static credential helper passed with `-c`; it reads the token/username from the
/// child environment (never from argv) and only answers `get` requests.
let git_credential_helper : String = "!f() { test \"$1\" = get || exit 0; echo username=${LIMES_GIT_USERNAME:-x-access-token}; echo password=$LIMES_GIT_TOKEN; }; f"

///|
/// A repository source resolved for a session: the sanitized URL, the requested ref (when
/// any), and the resolved 40-lowercase-hex commit.
#derive(Eq, Debug)
pub(all) struct GitSource {
  url : String
  ref : String?
  commit : String
}

///|
/// The result of a successful branch push.
#derive(Eq, Debug)
pub(all) struct PushResult {
  branch : String
  commit : String
}

// --- token resolution and child environment -------------------------------------------

///|
/// Read a git token file: missing, unreadable or empty is a clear error; a token is
/// trimmed and never echoed.
async fn read_git_token_file(path : String) -> Result[String, String] {
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return Err("git token file " + debug_quote(path) + " is missing")
  }
  let text = @fs.read_text(path) catch {
    error =>
      return Err(
        "could not read the git token file " +
        debug_quote(path) +
        ": " +
        error.to_string(),
      )
  }
  let token = text.trim().to_owned()
  if token.length() == 0 {
    return Err("the git token file " + debug_quote(path) + " is empty")
  }
  Ok(token)
}

///|
/// Resolve the git token, in order: `LIMES_GIT_TOKEN` (non-empty, trimmed) →
/// `LIMES_GIT_TOKEN_FILE` (explicit; missing/unreadable/empty is an error) → the
/// config-directory `git.token`: the parent of `LIMES_CONSOLE_SECRETS_DIR`, then
/// `LIMES_CONSOLE_CONFIG_DIR`, then the legacy sibling of `LIMES_PROVIDER_KEY_FILE`
/// (absent means anonymous; unreadable/empty is an error) → no token.
async fn resolve_git_token() -> Result[String?, String] {
  match @env.get_env_var(git_token_var) {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() > 0 {
        return Ok(Some(trimmed))
      }
    }
    None => ()
  }
  match @env.get_env_var(git_token_file_var) {
    Some(value) => {
      let path = value.trim().to_owned()
      if path.length() == 0 {
        return Err(
          "LIMES_GIT_TOKEN_FILE is set but empty; point it at a git token file",
        )
      }
      match read_git_token_file(path) {
        Ok(token) => return Ok(Some(token))
        Err(error) => return Err(error)
      }
    }
    None => ()
  }
  // Config-directory `git.token` candidates, in order. The local container mounts the
  // config dir at /config and the secret dir at /config/secrets, so the secret dir's
  // parent is the config dir; serve/K8s may set LIMES_CONSOLE_CONFIG_DIR directly; the
  // legacy provider-key sibling remains for K8s/legacy deployments.
  let candidates : Array[String] = []
  match @env.get_env_var("LIMES_CONSOLE_SECRETS_DIR") {
    Some(value) => {
      let secrets_dir = value.trim().to_owned()
      if secrets_dir.length() > 0 {
        match path_parent(secrets_dir, host_platform()) {
          Some(dir) => candidates.push(join_path(dir, "git.token"))
          None => ()
        }
      }
    }
    None => ()
  }
  match @env.get_env_var("LIMES_CONSOLE_CONFIG_DIR") {
    Some(value) => {
      let config_dir = value.trim().to_owned()
      if config_dir.length() > 0 {
        candidates.push(join_path(config_dir, "git.token"))
      }
    }
    None => ()
  }
  match @env.get_env_var("LIMES_PROVIDER_KEY_FILE") {
    Some(value) => {
      let key_file = value.trim().to_owned()
      if key_file.length() > 0 {
        match path_parent(key_file, host_platform()) {
          Some(dir) => candidates.push(join_path(dir, "git.token"))
          None => candidates.push("git.token")
        }
      }
    }
    None => ()
  }
  for sibling in candidates {
    let exists = @fs.exists(sibling) catch { _ => false }
    if exists {
      match read_git_token_file(sibling) {
        Ok(token) => return Ok(Some(token))
        Err(error) => return Err(error)
      }
    }
  }
  Ok(None)
}

///|
/// The git token username: `LIMES_GIT_USERNAME` when non-empty, else the GitHub-style
/// default.
fn resolve_git_username() -> String {
  match @env.get_env_var(git_username_var) {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() > 0 {
        trimmed
      } else {
        git_username_default
      }
    }
    None => git_username_default
  }
}

///|
/// The environment for one `git` child: the filtered console environment plus the
/// non-interactive/config lockdown variables and, when a token exists, the token and
/// username (for the static credential helper). The token never appears in argv.
fn git_child_env(token : String?, username : String) -> Map[String, String] {
  let env = filtered_env()
  env.set("GIT_TERMINAL_PROMPT", "0")
  env.set("GIT_CONFIG_NOSYSTEM", "1")
  env.set("GIT_CONFIG_GLOBAL", "/dev/null")
  env.set(git_username_var, username)
  match token {
    Some(value) => env.set(git_token_var, value)
    None => ()
  }
  env
}

///|
/// Replace every occurrence of the token in `text` with `<redacted>`.
fn redact_git_secret(text : String, token : String?) -> String {
  match token {
    Some(value) =>
      if value.length() > 0 {
        text.replace_all(old=value, new="<redacted>")
      } else {
        text
      }
    None => text
  }
}

///|
/// A short, redacted detail from a failed `git` run: stderr when present, else stdout,
/// trimmed and bounded to the last 2000 bytes.
fn git_failure_detail(output : CommandOutput, token : String?) -> String {
  let raw = if output.stderr.trim().length() > 0 {
    output.stderr
  } else {
    output.stdout
  }
  let redacted = redact_git_secret(raw, token).trim().to_owned()
  if redacted.length() == 0 {
    "git exited with status " + output.exit_code.to_string()
  } else {
    tail(redacted, 2000)
  }
}

///|
/// Confirm `git` is runnable before doing any work; a missing binary is the clear
/// console-image error.
async fn ensure_git_available() -> Result[Unit, String] {
  match run_program("git", ["--version"], filtered_env(), None, Some(10000)) {
    Ok(output) =>
      if output.exit_code == 0 {
        Ok(())
      } else {
        Err(git_not_available_message)
      }
    Err(_) => Err(git_not_available_message)
  }
}

///|
/// Run one `git` command with the token in the child env only (and the static credential
/// helper when a token exists).
async fn run_git(
  args : Array[String],
  token : String?,
  username : String,
  timeout_ms : Int32,
) -> Result[CommandOutput, String] {
  let argv : Array[String] = []
  match token {
    Some(_) => {
      argv.push("-c")
      argv.push("credential.helper=" + git_credential_helper)
    }
    None => ()
  }
  // Every `-C <dir>` target is marked safe for this invocation: the console may run as
  // root while a repo seed or ephemeral work copy is owned by the launcher user. The
  // option is scoped to the exact host directory, never `*`.
  let mut i = 0
  while i + 1 < args.length() {
    if args[i] == "-C" {
      argv.push("-c")
      argv.push("safe.directory=" + args[i + 1])
    }
    i += 1
  }
  for arg in args {
    argv.push(arg)
  }
  let env = git_child_env(token, username)
  match run_program("git", argv, env, None, Some(timeout_ms)) {
    Ok(output) => Ok(output)
    Err(error) => Err("could not run git: " + error)
  }
}

// --- validation -----------------------------------------------------------------------

///|
/// Whether `value` is a full 40-character lowercase hex commit id.
pub fn is_git_commit_sha(value : String) -> Bool {
  if value.length() != 40 {
    return false
  }
  for c in value {
    if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
      return false
    }
  }
  true
}

///|
/// Whether `value` is a commit-like ref: 7..40 hex characters (either case).
fn is_git_commit_ref(value : String) -> Bool {
  if value.length() < 7 || value.length() > 40 {
    return false
  }
  for c in value {
    let digit = c >= '0' && c <= '9'
    let lower = c >= 'a' && c <= 'f'
    let upper = c >= 'A' && c <= 'F'
    if !(digit || lower || upper) {
      return false
    }
  }
  true
}

///|
fn is_git_ref_char(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') ||
  (c >= 'A' && c <= 'Z') ||
  (c >= '0' && c <= '9') ||
  c == '.' ||
  c == '_' ||
  c == '/' ||
  c == '-'
}

///|
fn has_git_bad_chars(value : String) -> Bool {
  for c in value {
    if c.is_control() || c.is_whitespace() {
      return true
    }
  }
  false
}

///|
/// Validate a repository URL: trimmed, 1..2048 bytes, no whitespace/control, no leading
/// `-`, only `https://`, `http://` or `file://`, no userinfo, a non-empty host for
/// http(s), and an absolute path for `file://`. Returns the sanitized (trimmed) URL; the
/// error text points at the git token secret instead of credentials in the URL.
pub fn validate_git_url(raw : String) -> Result[String, String] {
  let url = raw.trim().to_owned()
  if url.length() == 0 {
    return Err(
      "invalid repository URL: a repository URL must not be empty; use https://, http:// or file:// (put the token in the git token secret, never in the URL)",
    )
  }
  if bytes_len(url) > 2048 {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " is too long (" +
      bytes_len(url).to_string() +
      " bytes; at most 2048)",
    )
  }
  if url.has_prefix("-") {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " must not start with \"-\"",
    )
  }
  if has_git_bad_chars(url) {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " must not contain whitespace or control characters (put the token in the git token secret, never in the URL)",
    )
  }
  if url.has_prefix("file://") {
    let rest = url[7:].to_owned()
    if !rest.has_prefix("/") {
      return Err(
        "invalid repository URL: " +
        debug_quote(url) +
        " must use an absolute file:// path (file:///...)",
      )
    }
    return Ok(url)
  }
  let rest = if url.has_prefix("https://") {
    url[8:].to_owned()
  } else if url.has_prefix("http://") {
    url[7:].to_owned()
  } else {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " must use https://, http:// or file:// (SSH remotes such as ssh:// or git@host:path are not supported; put the token in the git token secret, never in the URL)",
    )
  }
  let authority_end = match rest.find("/") {
    Some(index) => index
    None => rest.length()
  }
  let authority = rest[:authority_end].to_owned()
  if authority.length() == 0 {
    return Err(
      "invalid repository URL: " + debug_quote(url) + " must include a host",
    )
  }
  if authority.contains("@") {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " must not include userinfo (credentials); put the token in the git token secret, never in the URL",
    )
  }
  if authority.contains("?") || authority.contains("#") {
    return Err(
      "invalid repository URL: " +
      debug_quote(url) +
      " must include a host before any query or fragment",
    )
  }
  let host = match authority.find(":") {
    Some(index) => authority[:index].to_owned()
    None => authority
  }
  if host.length() == 0 {
    return Err(
      "invalid repository URL: " + debug_quote(url) + " must include a host",
    )
  }
  Ok(url)
}

///|
/// Validate an optional repository ref: trimmed; empty means `None`; at most 200 bytes;
/// no whitespace/control, no leading `-`, no `..`, no `//`, not ending `.lock`; a
/// 7..40-character hex value is a commit (full clone + detach), otherwise a branch/tag
/// name from `[A-Za-z0-9._/-]+` (shallow clone, `refs/heads/...` allowed).
pub fn validate_git_ref(raw : String) -> Result[String?, String] {
  let value = raw.trim().to_owned()
  if value.length() == 0 {
    return Ok(None)
  }
  if bytes_len(value) > 200 {
    return Err(
      "invalid repository ref: " +
      debug_quote(value) +
      " is too long (" +
      bytes_len(value).to_string() +
      " bytes; at most 200)",
    )
  }
  if has_git_bad_chars(value) {
    return Err(
      "invalid repository ref: " +
      debug_quote(value) +
      " must not contain whitespace or control characters",
    )
  }
  if value.has_prefix("-") {
    return Err(
      "invalid repository ref: " +
      debug_quote(value) +
      " must not start with \"-\"",
    )
  }
  if value.contains("..") || value.contains("//") || value.has_suffix(".lock") {
    return Err(
      "invalid repository ref: " +
      debug_quote(value) +
      " must not contain \"..\" or \"//\", or end with \".lock\"",
    )
  }
  if is_git_commit_ref(value) {
    return Ok(Some(value))
  }
  for c in value {
    if !is_git_ref_char(c) {
      return Err(
        "invalid repository ref: " +
        debug_quote(value) +
        " contains characters outside [A-Za-z0-9._/-] and is not a 7-40 character hex commit",
      )
    }
  }
  Ok(Some(value))
}

///|
/// Validate a push branch name: 1..200 bytes, `[A-Za-z0-9._/-]+`, no whitespace/control,
/// no leading `-`, no `..`, no `//`, no leading/trailing `/`, not ending `.lock`, and not
/// starting with `refs/` (`HEAD:refs/heads/<branch>` is the refspec the launcher builds).
pub fn validate_branch(raw : String) -> Result[String, String] {
  if raw.length() == 0 {
    return Err("invalid branch: a branch name must not be empty")
  }
  if bytes_len(raw) > 200 {
    return Err(
      "invalid branch: " +
      debug_quote(raw) +
      " is too long (" +
      bytes_len(raw).to_string() +
      " bytes; at most 200)",
    )
  }
  if has_git_bad_chars(raw) {
    return Err(
      "invalid branch: " +
      debug_quote(raw) +
      " must not contain whitespace or control characters",
    )
  }
  if raw.has_prefix("-") {
    return Err(
      "invalid branch: " + debug_quote(raw) + " must not start with \"-\"",
    )
  }
  if raw.has_prefix("refs/") {
    return Err(
      "invalid branch: " +
      debug_quote(raw) +
      " must not start with \"refs/\" (give a branch name, not a full ref)",
    )
  }
  if raw.has_prefix("/") || raw.has_suffix("/") {
    return Err(
      "invalid branch: " +
      debug_quote(raw) +
      " must not start or end with \"/\"",
    )
  }
  if raw.contains("..") || raw.contains("//") || raw.has_suffix(".lock") {
    return Err(
      "invalid branch: " +
      debug_quote(raw) +
      " must not contain \"..\" or \"//\", or end with \".lock\"",
    )
  }
  for c in raw {
    if !is_git_ref_char(c) {
      return Err(
        "invalid branch: " +
        debug_quote(raw) +
        " contains characters outside [A-Za-z0-9._/-]",
      )
    }
  }
  Ok(raw)
}

// --- repository/project materialization ----------------------------------------------

///|
/// The repository title for a URL: the last path segment, without a `.git` suffix and
/// trailing slashes; `repository` when the URL has no usable segment.
fn git_source_title(url : String) -> String {
  let mut trimmed = url
  while trimmed.has_suffix("/") {
    trimmed = trimmed[:trimmed.length() - 1].to_owned()
  }
  let last = match trimmed.rev_find("/") {
    Some(index) => {
      let start = index + 1
      trimmed[start:].to_owned()
    }
    None => trimmed
  }
  let title = if last.has_suffix(".git") {
    last[:last.length() - 4].to_owned()
  } else {
    last
  }
  if title.length() == 0 {
    "repository"
  } else {
    title
  }
}

///|
/// Recursively sum the regular-file bytes under a repository seed (including `.git`).
/// Symlinks and special files are not followed or counted.
async fn repo_seed_size(dir : String) -> Result[Int64, String] {
  let names = @fs.readdir(dir, sort=true) catch {
    error =>
      return Err(
        "could not read repository seed " +
        debug_quote(dir) +
        ": " +
        error.to_string(),
      )
  }
  let mut total : Int64 = 0
  for name in names {
    let path = join_path(dir, name)
    let kind = @fs.kind(path, follow_symlink=false) catch { _ => continue }
    match kind {
      Regular => {
        let size = @fs.file_size(path) catch {
          error =>
            return Err(
              "could not inspect repository seed " +
              debug_quote(path) +
              ": " +
              error.to_string(),
            )
        }
        total += size
      }
      Directory => {
        let sub = match repo_seed_size(path) {
          Ok(value) => value
          Err(error) => return Err(error)
        }
        total += sub
      }
      _ => ()
    }
  }
  Ok(total)
}

///|
/// Whether a seed directory already holds anything (or is a non-directory). A missing or
/// empty directory is available for a clone.
async fn seed_conflict(seed : String) -> Result[Bool, String] {
  let exists = @fs.exists(seed) catch { _ => false }
  if !exists {
    return Ok(false)
  }
  let kind = @fs.kind(seed, follow_symlink=false) catch {
    error =>
      return Err(
        "could not inspect workspace seed " +
        debug_quote(seed) +
        ": " +
        error.to_string(),
      )
  }
  match kind {
    Directory => {
      let entries = @fs.readdir(seed, sort=true) catch {
        error =>
          return Err(
            "could not read workspace seed " +
            debug_quote(seed) +
            ": " +
            error.to_string(),
          )
      }
      Ok(entries.length() > 0)
    }
    _ => Ok(true)
  }
}

///|
/// Best-effort removal of a repository seed after a failed clone/materialization.
async fn remove_seed_best_effort(seed : String) -> Unit {
  @fs.remove(seed, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// Materialize a git repository source into a session seed: clone `<url>` (a commit-like
/// ref uses a full clone plus a detached checkout; a branch/tag uses a depth-1 clone with
/// `--branch`) into `<home>/workspaces/<session>`, resolve HEAD to a 40-hex commit, enforce
/// the seed-size limit (`max_session_source_bytes`, including `.git`), and save one git
/// `sources` row with `file_sessions.mode = "repo"`. Refuses a session that already has
/// file facts or a non-empty seed. On any failure the seed is removed again; a DB failure
/// also leaves no seed.
pub async fn materialize_repo_source(
  home : String,
  session : String,
  url : String,
  ref : String?,
  limits : FileLimits,
) -> Result[GitSource, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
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
  let db = match open_facts_db(home, "could not read sources metadata") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  defer db.close()
  let existing_mode = match db.file_facts_mode(session) {
    Ok(value) => value
    Err(error) => return Err("could not read sources metadata: " + error)
  }
  match existing_mode {
    Some(mode) => {
      let suffix = if mode == "repo" {
        " already has a repository source"
      } else {
        " already has attached files"
      }
      return Err(conflict_prefix + "session " + debug_quote(session) + suffix)
    }
    None => ()
  }
  let seed = seed_dir(home, session)
  match seed_conflict(seed) {
    Ok(true) =>
      return Err(
        conflict_prefix +
        "workspace seed for session " +
        debug_quote(session) +
        " already exists and is not empty",
      )
    Ok(false) => ()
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
  match ensure_private_dir(workspaces_root(home)) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let checkout_ref = match requested_ref {
    Some(value) if is_git_commit_ref(value) => Some(value)
    _ => None
  }
  let clone_args : Array[String] = if checkout_ref is Some(_) {
    ["clone", "--no-checkout", "--", clean_url, seed]
  } else {
    let args : Array[String] = ["clone", "--depth", "1"]
    match requested_ref {
      Some(value) => {
        args.push("--branch")
        args.push(value)
      }
      None => ()
    }
    args.push("--")
    args.push(clean_url)
    args.push(seed)
    args
  }
  let cloned = match run_git(clone_args, token, username, git_timeout_ms) {
    Ok(output) => output
    Err(error) => {
      remove_seed_best_effort(seed)
      return Err(
        "could not clone repository " +
        debug_quote(clean_url) +
        ": " +
        redact_git_secret(error, token),
      )
    }
  }
  if cloned.exit_code != 0 {
    remove_seed_best_effort(seed)
    return Err(
      "could not clone repository " +
      debug_quote(clean_url) +
      ": " +
      git_failure_detail(cloned, token),
    )
  }
  match checkout_ref {
    Some(ref_value) => {
      let checked_out = match
        run_git(
          ["-C", seed, "checkout", "--detach", ref_value],
          token,
          username,
          git_timeout_ms,
        ) {
        Ok(output) => output
        Err(error) => {
          remove_seed_best_effort(seed)
          return Err(
            "could not check out repository ref " +
            debug_quote(ref_value) +
            ": " +
            redact_git_secret(error, token),
          )
        }
      }
      if checked_out.exit_code != 0 {
        remove_seed_best_effort(seed)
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
    run_git(["-C", seed, "rev-parse", "HEAD"], token, username, git_timeout_ms) {
    Ok(output) => output
    Err(error) => {
      remove_seed_best_effort(seed)
      return Err(
        "could not resolve the repository commit: " +
        redact_git_secret(error, token),
      )
    }
  }
  if rev.exit_code != 0 {
    remove_seed_best_effort(seed)
    return Err(
      "could not resolve the repository commit: " +
      git_failure_detail(rev, token),
    )
  }
  let commit = redact_git_secret(rev.stdout, token).trim().to_owned()
  if !is_git_commit_sha(commit) {
    remove_seed_best_effort(seed)
    return Err(
      "could not resolve the repository commit: git reported " +
      debug_quote(commit) +
      ", expected 40 lowercase hex characters",
    )
  }
  let seed_bytes = match repo_seed_size(seed) {
    Ok(value) => value
    Err(error) => {
      remove_seed_best_effort(seed)
      return Err(error)
    }
  }
  if seed_bytes > limits.max_session_source_bytes {
    remove_seed_best_effort(seed)
    return Err(
      too_large_prefix +
      "repository seed for session " +
      debug_quote(session) +
      " is " +
      seed_bytes.to_string() +
      " bytes; the limit is " +
      limits.max_session_source_bytes.to_string() +
      " bytes",
    )
  }
  let row : @db.SourceRow = {
    id: random_id(source_id_prefix),
    session,
    kind: "git",
    title: git_source_title(clean_url),
    path: "",
    bytes: 0L,
    sha256: "",
    original_name: clean_url,
    created_at: now_seconds(),
    url: Some(clean_url),
    ref: requested_ref,
    commit: Some(commit),
  }
  match db.save_sources(session, "repo", [row]) {
    Ok(_) => ()
    Err(error) => {
      remove_seed_best_effort(seed)
      return Err("could not save repository source metadata: " + error)
    }
  }
  Ok(GitSource::{ url: clean_url, ref: requested_ref, commit, })
}

///|
/// Write operator-authored project instructions to the human channel at
/// `<home>/human/<session>/project.md` (0644; human-channel directories 0755). The file
/// is written to a sibling temp file and renamed into place so a symlink at the target is
/// replaced rather than followed; content is verbatim.
async fn write_project_instructions(
  home : String,
  session : String,
  instructions : String,
) -> Result[Unit, String] {
  let human = human_dir(home, session)
  match ensure_human_dir_mode(human) {
    Ok(_) => ()
    Err(error) =>
      return Err(
        "could not prepare the human channel for project instructions: " + error,
      )
  }
  let target = join_path(human, "project.md")
  let target_kind = @fs.kind(target, follow_symlink=false) catch {
    _ => @fs.Unknown
  }
  match target_kind {
    Unknown => ()
    Regular => ()
    _ =>
      return Err(
        conflict_prefix +
        debug_quote(target) +
        " exists and is not a regular file",
      )
  }
  let temp = join_path(human, "project.md.tmp")
  @fs.write_text(
    temp,
    instructions,
    create_mode=CreateOrTruncate,
    permission=0o644,
  ) catch {
    error => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not write the project instructions: " + error.to_string(),
      )
    }
  }
  @fs.chmod(temp, 0o644) catch {
    _ => ()
  }
  @fs.rename(temp, target, replace=true) catch {
    error => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      return Err(
        "could not write the project instructions: " + error.to_string(),
      )
    }
  }
  Ok(())
}

///|
/// Materialize a session from a Project: load the project (missing is
/// `not found: project "<id>"`), clone its repository via `materialize_repo_source`, then
/// write its instructions (when non-empty) to `<home>/human/<session>/project.md`. A
/// human-channel write failure rolls the seed and source rows back.
pub async fn materialize_project_source(
  home : String,
  session : String,
  project_id : String,
  limits : FileLimits,
) -> Result[(GitSource, @db.ProjectRow), String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let db = match open_facts_db(home, "could not read project") {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let project = match db.get_project(project_id) {
    Ok(Some(value)) => value
    Ok(None) => {
      db.close()
      return Err(not_found_prefix + "project " + debug_quote(project_id))
    }
    Err(error) => {
      db.close()
      return Err("could not read project: " + error)
    }
  }
  db.close()
  let git = match
    materialize_repo_source(
      home,
      session,
      project.repo_url,
      project.ref,
      limits,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if project.instructions.length() > 0 {
    match write_project_instructions(home, session, project.instructions) {
      Ok(_) => ()
      Err(error) => {
        let _ = rollback_repo_source(home, session)
        return Err(error)
      }
    }
  }
  Ok((git, project))
}

///|
/// Best-effort rollback of a repository/project materialization: remove the seed and its
/// `sources`/`file_sessions` rows, remove `<home>/human/<session>/project.md`, and prune
/// the human session directory when it is then empty. Missing paths/rows are ignored; the
/// session record is untouched.
pub async fn rollback_repo_source(
  home : String,
  session : String,
) -> Result[Unit, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  let errors : Array[String] = []
  let seed = seed_dir(home, session)
  @fs.remove(seed, recursive=true, allow_missing=true) catch {
    error =>
      errors.push("could not remove repository seed: " + error.to_string())
  }
  match open_facts_db(home, "could not remove sources metadata") {
    Ok(db) => {
      defer db.close()
      match db.delete_sources(session) {
        Ok(_) => ()
        Err(error) => errors.push("could not remove sources metadata: " + error)
      }
    }
    Err(error) => errors.push(error)
  }
  let human = human_dir(home, session)
  let project_md = join_path(human, "project.md")
  @fs.remove(project_md, allow_missing=true) catch {
    error => errors.push("could not remove project.md: " + error.to_string())
  }
  let remaining = @fs.readdir(human, sort=true) catch { _ => ["<unreadable>"] }
  if remaining.length() == 0 {
    @fs.remove(human, allow_missing=true) catch {
      _ => ()
    }
  }
  if errors.length() > 0 {
    Err(errors.join("; "))
  } else {
    Ok(())
  }
}

// --- push -----------------------------------------------------------------------------

///|
/// The exact message when a push targets a session that is still running.
fn git_push_running_error(session : String) -> String {
  "session " +
  debug_quote(session) +
  " is still running: stop it before pushing"
}

///|
/// The exact message when a repo session has no new commits or working-tree changes
/// beyond its base commit.
fn git_push_no_changes_error(session : String, base : String) -> String {
  "no changes to push: session " +
  debug_quote(session) +
  " has no commits or working-tree changes beyond " +
  base
}

///|
/// The exact message when a session has no git repository source.
fn git_no_source_error(session : String) -> String {
  "session " + debug_quote(session) + " has no git repository source"
}

///|
/// The exact message when a repo session's working copy is gone.
fn git_workdir_gone_error(session : String) -> String {
  "the working copy for session " +
  debug_quote(session) +
  " is gone; nothing to push"
}

///|
/// Whether a push error is the "session is still running" refusal.
pub fn is_git_push_running(error : String) -> Bool {
  error.has_suffix(" is still running: stop it before pushing")
}

///|
/// Whether a push error is the "no changes to push" conflict.
pub fn is_git_no_changes(error : String) -> Bool {
  error.has_prefix("no changes to push: ")
}

///|
/// Whether a push error is a failed git add/commit/rev-parse/push operation (already
/// redacted).
pub fn is_git_push_failure(error : String) -> Bool {
  error.has_prefix("push failed for branch ")
}

///|
/// Whether an error says the session has no git repository source.
pub fn is_git_no_source(error : String) -> Bool {
  error.has_suffix(" has no git repository source")
}

///|
/// Whether an error says the repo session's working copy is gone.
pub fn is_git_workdir_gone(error : String) -> Bool {
  error.has_suffix(" is gone; nothing to push")
}

///|
/// Whether an error is a validation failure for a repository URL, ref or push branch.
pub fn is_git_input_error(error : String) -> Bool {
  error.has_prefix("invalid repository URL: ") ||
  error.has_prefix("invalid repository ref: ") ||
  error.has_prefix("invalid branch: ")
}

///|
/// Whether an error is a clone/checkout/rev-parse failure (remote or auth trouble).
pub fn is_git_clone_failure(error : String) -> Bool {
  error.has_prefix("could not clone repository ") ||
  error.has_prefix("could not check out repository ref ") ||
  error.has_prefix("could not resolve the repository commit")
}

///|
/// Push a finished repository session's work copy to its source remote. Requires the
/// session record directory and the working copy `<home>/ephemeral/<session>/work`, a
/// non-running session, and one git source row (URL + base commit). Any uncommitted
/// changes are staged (`add -A`) and committed as `Limes <agent@localhost>` with message
/// `limes: session <id>`; if the agent already committed, no new commit is made. A HEAD
/// equal to the source's base commit is a no-changes conflict. The push is
/// `HEAD:refs/heads/<branch>` with no force, default branch `limes/<session>`. Neither
/// `workspace.diff`, the seed nor the human channel is changed.
pub async fn push_session_branch(
  home : String,
  session : String,
  branch : String?,
) -> Result[PushResult, String] {
  match validate_session_id(session) {
    Err(error) => return Err("invalid session id: " + error)
    Ok(_) => ()
  }
  if session_running(home, session) {
    return Err(git_push_running_error(session))
  }
  let session_dir = session_dir_path(home, session)
  if !path_is_dir(session_dir) {
    return Err(not_found_prefix + "session " + debug_quote(session))
  }
  let work = work_dir(home, session)
  if !path_is_dir(work) {
    return Err(git_workdir_gone_error(session))
  }
  let sources = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let mut git_source : Source? = None
  for source in sources {
    if source.kind == "git" {
      git_source = Some(source)
    }
  }
  let source = match git_source {
    Some(value) => value
    None => return Err(git_no_source_error(session))
  }
  let url = match source.url {
    Some(value) => value
    None => return Err(git_no_source_error(session))
  }
  let base = match source.commit {
    Some(value) => value
    None => return Err(git_no_source_error(session))
  }
  let resolved_branch = match branch {
    Some(value) =>
      match validate_branch(value) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    None => {
      let default_branch = "limes/" + session
      match validate_branch(default_branch) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
    }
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
  let failure_prefix = "push failed for branch " +
    debug_quote(resolved_branch) +
    ": "
  // Stage every working-tree change (new, modified, deleted) in the ephemeral copy.
  match run_git(["-C", work, "add", "-A"], token, username, git_timeout_ms) {
    Ok(output) =>
      if output.exit_code != 0 {
        return Err(failure_prefix + git_failure_detail(output, token))
      }
    Err(error) => return Err(failure_prefix + redact_git_secret(error, token))
  }
  let staged = match
    run_git(
      ["-C", work, "diff", "--cached", "--quiet"],
      token,
      username,
      git_timeout_ms,
    ) {
    Ok(output) => output
    Err(error) => return Err(failure_prefix + redact_git_secret(error, token))
  }
  match staged.exit_code {
    0 => ()
    1 =>
      match
        run_git(
          [
            "-C",
            work,
            "-c",
            "user.name=Limes",
            "-c",
            "user.email=agent@localhost",
            "commit",
            "-m",
            "limes: session " + session,
          ],
          token,
          username,
          git_timeout_ms,
        ) {
        Ok(output) =>
          if output.exit_code != 0 {
            return Err(failure_prefix + git_failure_detail(output, token))
          }
        Err(error) =>
          return Err(failure_prefix + redact_git_secret(error, token))
      }
    _ => return Err(failure_prefix + git_failure_detail(staged, token))
  }
  let rev = match
    run_git(["-C", work, "rev-parse", "HEAD"], token, username, git_timeout_ms) {
    Ok(output) => output
    Err(error) => return Err(failure_prefix + redact_git_secret(error, token))
  }
  if rev.exit_code != 0 {
    return Err(failure_prefix + git_failure_detail(rev, token))
  }
  let commit = redact_git_secret(rev.stdout, token).trim().to_owned()
  if !is_git_commit_sha(commit) {
    return Err(
      failure_prefix +
      "git reported HEAD as " +
      debug_quote(commit) +
      ", expected 40 lowercase hex characters",
    )
  }
  if commit == base {
    return Err(git_push_no_changes_error(session, base))
  }
  match
    run_git(
      ["-C", work, "push", url, "HEAD:refs/heads/" + resolved_branch],
      token,
      username,
      git_timeout_ms,
    ) {
    Ok(output) =>
      if output.exit_code != 0 {
        return Err(failure_prefix + git_failure_detail(output, token))
      }
    Err(error) => return Err(failure_prefix + redact_git_secret(error, token))
  }
  Ok(PushResult::{ branch: resolved_branch, commit, })
}
