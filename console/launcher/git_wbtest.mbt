///|
/// Whitebox tests for P1b Git support: token resolution/env filtering/redaction,
/// URL/ref/branch validation, repository and project materialization, rollback and push
/// (local bare-repository fixtures; no network, no token ever leaves the git child).

///|
let git_test_lock : @async.Mutex = @async.Mutex::Mutex()

///|
async fn git_lock() -> Unit {
  git_test_lock.acquire()
}

///|
fn git_unlock() -> Unit {
  git_test_lock.release()
}

///|
#cfg(not(platform="windows"))
#derive(Eq, Debug)
struct GitFixture {
  bare : String
  work : String
  url : String
  c1 : String
  c2 : String
}

///|
#cfg(not(platform="windows"))
fn g_env() -> Map[String, String] {
  let env = filtered_env()
  env.set("GIT_AUTHOR_NAME", "Test")
  env.set("GIT_AUTHOR_EMAIL", "test@example.com")
  env.set("GIT_COMMITTER_NAME", "Test")
  env.set("GIT_COMMITTER_EMAIL", "test@example.com")
  env
}

///|
#cfg(not(platform="windows"))
async fn g_run(args : Array[String], cwd : String?) -> CommandOutput {
  let full : Array[String] = []
  match cwd {
    Some(dir) => {
      full.push("-C")
      full.push(dir)
    }
    None => ()
  }
  for arg in args {
    full.push(arg)
  }
  match run_program("git", full, g_env(), None, Some(30000)) {
    Ok(output) => output
    Err(error) => abort("git spawn failed: " + error)
  }
}

///|
#cfg(not(platform="windows"))
async fn g_must(args : Array[String], cwd : String?) -> CommandOutput {
  let output = g_run(args, cwd)
  if output.exit_code != 0 {
    abort("git failed (" + args.join(" ") + "): " + output.stderr)
  }
  output
}

///|
#cfg(not(platform="windows"))
async fn g_stdout(args : Array[String], cwd : String?) -> String {
  g_must(args, cwd).stdout.trim().to_owned()
}

///|
/// Build a local bare repository with two commits on `main`, a `feature` branch and a
/// `v1` tag, all at commit 1.
#cfg(not(platform="windows"))
async fn g_fixture(home : String, name : String) -> GitFixture {
  let root = join_path(home, "git-fixtures")
  @fs.mkdir(root, recursive=true, allow_existing=true) catch {
    error => abort("could not create fixture root: " + error.to_string())
  }
  let bare = join_path(root, name + ".git")
  let work = join_path(root, name + "-src")
  g_must(["init", "--bare", "--initial-branch=main", bare], None) |> ignore
  g_must(["init", "--initial-branch=main", work], None) |> ignore
  fh_write_text_file(join_path(work, "a.txt"), "one\n")
  g_must(["add", "-A"], Some(work)) |> ignore
  g_must(["commit", "-m", "seed one"], Some(work)) |> ignore
  let c1 = g_stdout(["rev-parse", "HEAD"], Some(work))
  fh_write_text_file(join_path(work, "b.txt"), "two\n")
  g_must(["add", "-A"], Some(work)) |> ignore
  g_must(["commit", "-m", "seed two"], Some(work)) |> ignore
  let c2 = g_stdout(["rev-parse", "HEAD"], Some(work))
  g_must(["push", bare, "main:refs/heads/main"], Some(work)) |> ignore
  g_must(["branch", "feature", c1], Some(work)) |> ignore
  g_must(["push", bare, "feature:refs/heads/feature"], Some(work)) |> ignore
  g_must(["tag", "v1", c1], Some(work)) |> ignore
  g_must(["push", bare, "v1"], Some(work)) |> ignore
  GitFixture::{ bare, work, url: "file://" + bare, c1, c2, }
}

///|
#cfg(not(platform="windows"))
async fn g_work_copy(home : String, session : String) -> String {
  fh_mkdir(session_dir_path(home, session))
  let seed = seed_dir(home, session)
  let work = work_dir(home, session)
  fh_mkdir(work)
  match socket_copy_workspace_entries(seed, work) {
    Ok(_) => ()
    Err(error) => fail("could not copy work copy: " + error)
  }
  work
}

///|
#cfg(not(platform="windows"))
fn g_insert_project(
  home : String,
  id : String,
  name : String,
  repo_url : String,
  ref : String?,
  instructions : String,
) -> Unit raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open DB: " + error)
  }
  let now = now_seconds()
  match
    db.insert_project(@db.ProjectRow::{
      id,
      name,
      repo_url,
      ref,
      instructions,
      created_at: now,
      updated_at: now,
    }) {
    Ok(_) => ()
    Err(error) => fail("could not insert project: " + error)
  }
  db.close()
}

///|
#cfg(not(platform="windows"))
fn g_source_rows(home : String, session : String) -> Array[@db.SourceRow] raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open DB: " + error)
  }
  defer db.close()
  match db.list_sources(session) {
    Ok(rows) => rows
    Err(error) => fail("could not list sources: " + error)
  }
}

///|
#cfg(not(platform="windows"))
fn g_facts_mode(home : String, session : String) -> String? raise {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open DB: " + error)
  }
  defer db.close()
  match db.file_facts_mode(session) {
    Ok(mode) => mode
    Err(error) => fail("could not read mode: " + error)
  }
}

///|
#cfg(not(platform="windows"))
fn g_json_field(value : @json.Json, key : String) -> String? {
  match value {
    @json.Json::Object(fields) =>
      match fields.get(key) {
        Some(@json.Json::String(text)) => Some(text)
        _ => None
      }
    _ => None
  }
}

// --- validation -----------------------------------------------------------------------

///|
test "git: URL validation accepts http(s) and absolute file URLs, refuses the rest" {
  for
    url in [
      "https://github.com/org/repo.git", "http://localhost:8080/repo.git", "http://example.com/r",
      "file:///tmp/repo.git", "file:///state/git-fixtures/repo.git",
    ] {
    @debug.assert_eq(validate_git_url("  " + url + "  "), Ok(url))
  }
  let bad = [
    "", "   ", "ssh://git@github.com/org/repo.git", "git@github.com:org/repo.git",
    "https://user:pass@github.com/org/repo.git", "https://@github.com/org/repo.git",
    "https:///org/repo.git", "https://:8080/repo.git", "file://relative/path", "file://",
    "ftp://example.com/repo.git", "-https://example.com/x", "https://example.com/repo with space",
    "https://example.com/repo\tx",
  ]
  for url in bad {
    match validate_git_url(url) {
      Ok(_) => fail("URL should be rejected: " + debug_quote(url))
      Err(error) => {
        check(
          error.has_prefix("invalid repository URL: "),
          "URL error prefix: " + error,
        )
        check(
          error.contains("git token secret") ||
          error.contains("absolute file:// path") ||
          error.has_prefix("invalid repository URL: a repository URL") ||
          error.contains("must not start with") ||
          error.contains("must include a host") ||
          error.contains("must not contain whitespace") ||
          error.contains("must not include userinfo"),
          "URL error points at the rule: " + error,
        )
      }
    }
  }
  let too_long = "https://example.com/" + "a".repeat(2048)
  check(validate_git_url(too_long) is Err(_), "URL over 2048 bytes is rejected")
}

///|
test "git: ref validation distinguishes commits from branch/tag names" {
  @debug.assert_eq(validate_git_ref(""), Ok(None))
  @debug.assert_eq(validate_git_ref("   "), Ok(None))
  @debug.assert_eq(validate_git_ref(" main "), Ok(Some("main")))
  @debug.assert_eq(validate_git_ref("feature/x"), Ok(Some("feature/x")))
  @debug.assert_eq(
    validate_git_ref("refs/heads/main"),
    Ok(Some("refs/heads/main")),
  )
  @debug.assert_eq(validate_git_ref("abcdef1"), Ok(Some("abcdef1")))
  @debug.assert_eq(validate_git_ref("ABCDEF1"), Ok(Some("ABCDEF1")))
  let full = "0123456789abcdef0123456789abcdef01234567"
  @debug.assert_eq(validate_git_ref(full), Ok(Some(full)))
  for
    ref in [
      "-main", "a..b", "a//b", "main.lock", "bad ref", "a~b", "a:b", "a?b",
    ] {
    match validate_git_ref(ref) {
      Ok(_) => fail("ref should be rejected: " + ref)
      Err(error) =>
        check(
          error.has_prefix("invalid repository ref: "),
          "ref error prefix: " + error,
        )
    }
  }
  check(
    validate_git_ref("a".repeat(201)) is Err(_),
    "ref over 200 bytes rejected",
  )
}

///|
test "git: branch validation enforces the push-branch rules" {
  for branch in ["limes/session-1", "feature/x", "main", "release-1.0"] {
    @debug.assert_eq(validate_branch(branch), Ok(branch))
  }
  for
    branch in [
      "", "-main", "refs/heads/main", "/main", "main/", "a..b", "a//b", "main.lock",
      "bad branch", "a:b", "a~b",
    ] {
    match validate_branch(branch) {
      Ok(_) => fail("branch should be rejected: " + debug_quote(branch))
      Err(error) =>
        check(
          error.has_prefix("invalid branch: "),
          "branch error prefix: " + error,
        )
    }
  }
  check(
    validate_branch("a".repeat(201)) is Err(_),
    "branch over 200 bytes rejected",
  )
}

// --- token resolution, env filtering, redaction ---------------------------------------

///|
async test "git: token resolution precedence, file errors and filtered child env" {
  git_lock()
  defer git_unlock()
  let root = @fs.tmpdir(prefix="limes-git-token")
  let provider_key = join_path(root, "provider.key")
  fh_write_text_file(provider_key, "sk-test\n")
  let token_file = join_path(root, "explicit.token")
  fh_write_text_file(token_file, "  tok-file  \n")
  // Save/restore any ambient git env.
  let old_token = @env.get_env_var("LIMES_GIT_TOKEN")
  let old_file = @env.get_env_var("LIMES_GIT_TOKEN_FILE")
  let old_key_file = @env.get_env_var("LIMES_PROVIDER_KEY_FILE")
  let old_secrets_dir = @env.get_env_var("LIMES_CONSOLE_SECRETS_DIR")
  let old_config_dir = @env.get_env_var("LIMES_CONSOLE_CONFIG_DIR")
  let old_user = @env.get_env_var("LIMES_GIT_USERNAME")
  defer {
    match old_token {
      Some(v) => @env.set_env_var("LIMES_GIT_TOKEN", v)
      None => @env.unset_env_var("LIMES_GIT_TOKEN")
    }
    match old_file {
      Some(v) => @env.set_env_var("LIMES_GIT_TOKEN_FILE", v)
      None => @env.unset_env_var("LIMES_GIT_TOKEN_FILE")
    }
    match old_key_file {
      Some(v) => @env.set_env_var("LIMES_PROVIDER_KEY_FILE", v)
      None => @env.unset_env_var("LIMES_PROVIDER_KEY_FILE")
    }
    match old_secrets_dir {
      Some(v) => @env.set_env_var("LIMES_CONSOLE_SECRETS_DIR", v)
      None => @env.unset_env_var("LIMES_CONSOLE_SECRETS_DIR")
    }
    match old_config_dir {
      Some(v) => @env.set_env_var("LIMES_CONSOLE_CONFIG_DIR", v)
      None => @env.unset_env_var("LIMES_CONSOLE_CONFIG_DIR")
    }
    match old_user {
      Some(v) => @env.set_env_var("LIMES_GIT_USERNAME", v)
      None => @env.unset_env_var("LIMES_GIT_USERNAME")
    }
  }
  @env.unset_env_var("LIMES_GIT_TOKEN")
  @env.unset_env_var("LIMES_GIT_TOKEN_FILE")
  @env.unset_env_var("LIMES_PROVIDER_KEY_FILE")
  @env.unset_env_var("LIMES_CONSOLE_SECRETS_DIR")
  @env.unset_env_var("LIMES_CONSOLE_CONFIG_DIR")
  @env.unset_env_var("LIMES_GIT_USERNAME")
  // No token configured: anonymous.
  @debug.assert_eq(resolve_git_token(), Ok(None))
  @debug.assert_eq(resolve_git_username(), "x-access-token")
  @env.set_env_var("LIMES_GIT_USERNAME", " oauth2 ")
  @debug.assert_eq(resolve_git_username(), "oauth2")
  // The config-dir git.token, found as the parent of LIMES_CONSOLE_SECRETS_DIR
  // (/config/secrets -> /config/git.token in the local container).
  let config_root = join_path(root, "config")
  let secrets_dir = join_path(config_root, "secrets")
  @fs.mkdir(secrets_dir, recursive=true, allow_existing=true)
  let config_token = join_path(config_root, "git.token")
  @env.set_env_var("LIMES_CONSOLE_SECRETS_DIR", secrets_dir)
  @debug.assert_eq(resolve_git_token(), Ok(None))
  fh_write_text_file(config_token, "config-tok\n")
  @debug.assert_eq(resolve_git_token(), Ok(Some("config-tok")))
  // An empty config-dir token is a clear error, not anonymous.
  fh_write_text_file(config_token, "   \n")
  match resolve_git_token() {
    Ok(_) => fail("empty config-dir token must error")
    Err(error) =>
      check(error.contains("is empty"), "empty token error: " + error)
  }
  fh_write_text_file(config_token, "config-tok\n")
  // LIMES_CONSOLE_CONFIG_DIR is the second config-dir fallback.
  let other_dir = join_path(root, "other-config")
  @fs.mkdir(other_dir, recursive=true, allow_existing=true)
  let other_token = join_path(other_dir, "git.token")
  fh_write_text_file(other_token, "other-config-tok\n")
  @env.unset_env_var("LIMES_CONSOLE_SECRETS_DIR")
  @env.set_env_var("LIMES_CONSOLE_CONFIG_DIR", other_dir)
  @debug.assert_eq(resolve_git_token(), Ok(Some("other-config-tok")))
  @env.unset_env_var("LIMES_CONSOLE_CONFIG_DIR")
  // Legacy sibling git.token beside LIMES_PROVIDER_KEY_FILE (K8s/legacy only).
  @env.set_env_var("LIMES_PROVIDER_KEY_FILE", provider_key)
  @debug.assert_eq(resolve_git_token(), Ok(None))
  let sibling = join_path(root, "git.token")
  fh_write_text_file(sibling, "sibling-tok\n")
  @debug.assert_eq(resolve_git_token(), Ok(Some("sibling-tok")))
  @env.unset_env_var("LIMES_PROVIDER_KEY_FILE")
  // Explicit token file beats sibling, and is trimmed.
  @env.set_env_var("LIMES_GIT_TOKEN_FILE", token_file)
  @debug.assert_eq(resolve_git_token(), Ok(Some("tok-file")))
  // Missing explicit file is an error.
  @env.set_env_var("LIMES_GIT_TOKEN_FILE", join_path(root, "missing.token"))
  match resolve_git_token() {
    Ok(_) => fail("missing token file must error")
    Err(error) =>
      check(
        error.contains("git token file") && error.contains("is missing"),
        "missing token error: " + error,
      )
  }
  // Env token beats everything and is trimmed.
  @env.set_env_var("LIMES_GIT_TOKEN_FILE", join_path(root, "missing.token"))
  @env.set_env_var("LIMES_GIT_TOKEN", "  env-tok  ")
  @debug.assert_eq(resolve_git_token(), Ok(Some("env-tok")))
  // filtered_env excludes both token variables (and the child env adds the token back).
  let filtered = filtered_env()
  check(
    filtered.get("LIMES_GIT_TOKEN") is None,
    "filtered_env drops LIMES_GIT_TOKEN",
  )
  check(
    filtered.get("LIMES_GIT_TOKEN_FILE") is None,
    "filtered_env drops LIMES_GIT_TOKEN_FILE",
  )
  let child = git_child_env(Some("env-tok"), "oauth2")
  @debug.assert_eq(child.get("LIMES_GIT_TOKEN"), Some("env-tok"))
  @debug.assert_eq(child.get("LIMES_GIT_USERNAME"), Some("oauth2"))
  @debug.assert_eq(child.get("GIT_TERMINAL_PROMPT"), Some("0"))
  @debug.assert_eq(child.get("GIT_CONFIG_NOSYSTEM"), Some("1"))
  @debug.assert_eq(child.get("GIT_CONFIG_GLOBAL"), Some("/dev/null"))
  // Redaction replaces every occurrence of the token in output/error detail.
  let output : CommandOutput = {
    exit_code: 128,
    stdout: "",
    stderr: "fatal: https://user:" + "sec-ret" + "@host/repo failed sec-ret",
  }
  let detail = git_failure_detail(output, Some("sec-ret"))
  check(!detail.contains("sec-ret"), "token removed from detail: " + detail)
  check(detail.contains("<redacted>"), "detail shows <redacted>: " + detail)
  @debug.assert_eq(
    redact_git_secret("a sec-ret b", Some("sec-ret")),
    "a <redacted> b",
  )
  cleanup(root)
}

// --- repository materialization -------------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "git: clone default branch, record repo rows and read them back" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-clone-default")
  let fixture = g_fixture(home, "repo")
  let limits = FileLimits::default()
  let session = "s-repo"
  let source = match
    materialize_repo_source(home, session, fixture.url, None, limits) {
    Ok(value) => value
    Err(error) => fail("clone failed: " + error)
  }
  @debug.assert_eq(source.url, fixture.url)
  @debug.assert_eq(source.ref, None)
  @debug.assert_eq(source.commit, fixture.c2)
  // The seed root is the repository itself (including .git), not sources/.
  check(fh_exists(join_path(seed_dir(home, session), "a.txt")), "seed a.txt")
  check(fh_exists(join_path(seed_dir(home, session), "b.txt")), "seed b.txt")
  check(fh_exists(join_path(seed_dir(home, session), ".git")), "seed .git")
  check(
    !fh_exists(join_path(seed_dir(home, session), "sources")),
    "repo seed has no sources/ subdirectory",
  )
  @debug.assert_eq(g_facts_mode(home, session), Some("repo"))
  let rows = g_source_rows(home, session)
  @debug.assert_eq(rows.length(), 1)
  let row = rows[0]
  check(row.id.has_prefix("src_"), "git source id prefix: " + row.id)
  @debug.assert_eq(row.kind, "git")
  @debug.assert_eq(row.title, "repo")
  @debug.assert_eq(row.path, "")
  @debug.assert_eq(row.bytes, 0L)
  @debug.assert_eq(row.sha256, "")
  @debug.assert_eq(row.original_name, fixture.url)
  @debug.assert_eq(row.url, Some(fixture.url))
  @debug.assert_eq(row.ref, None)
  @debug.assert_eq(row.commit, Some(fixture.c2))
  check(row.created_at > 0L, "created_at set")
  // GET /sources shape: git keys present; an upload source has none of them.
  let listed = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => fail("session_sources failed: " + error)
  }
  @debug.assert_eq(listed.length(), 1)
  @debug.assert_eq(listed[0].kind, "git")
  @debug.assert_eq(listed[0].url, Some(fixture.url))
  @debug.assert_eq(listed[0].commit, Some(fixture.c2))
  let json = listed[0].to_json()
  @debug.assert_eq(g_json_field(json, "url"), Some(fixture.url))
  @debug.assert_eq(g_json_field(json, "commit"), Some(fixture.c2))
  @debug.assert_eq(g_json_field(json, "ref"), None)
  check(json.stringify().contains("\"url\""), "git JSON has url")
  // Source downloads refuse a git source with a clear message.
  let path_result = match source_path(home, session, row.id) {
    Ok(_) => fail("source_path must refuse a git source")
    Err(error) => error
  }
  check(
    path_result.has_prefix("invalid path: ") &&
    path_result.contains("is a git repository, not a downloadable file"),
    "source_path git refusal: " + path_result,
  )
  let read_result = match read_source_file(home, session, row.id) {
    Ok(_) => fail("read_source_file must refuse a git source")
    Err(error) => error
  }
  check(
    read_result.contains("is a git repository, not a downloadable file"),
    "read_source_file git refusal: " + read_result,
  )
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: clone a branch, a tag and a commit ref (full clone + detach)" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-clone-refs")
  let fixture = g_fixture(home, "refs")
  let limits = FileLimits::default()
  // Branch ref: shallow clone at c1.
  let by_branch = match
    materialize_repo_source(
      home,
      "s-branch",
      fixture.url,
      Some("feature"),
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("branch clone failed: " + error)
  }
  @debug.assert_eq(by_branch.commit, fixture.c1)
  @debug.assert_eq(by_branch.ref, Some("feature"))
  check(
    fh_exists(join_path(seed_dir(home, "s-branch"), "a.txt")),
    "branch a.txt",
  )
  check(
    !fh_exists(join_path(seed_dir(home, "s-branch"), "b.txt")),
    "branch clone stops at c1",
  )
  @debug.assert_eq(g_source_rows(home, "s-branch")[0].ref, Some("feature"))
  // Tag ref: shallow clone --branch v1.
  let by_tag = match
    materialize_repo_source(home, "s-tag", fixture.url, Some("v1"), limits) {
    Ok(value) => value
    Err(error) => fail("tag clone failed: " + error)
  }
  @debug.assert_eq(by_tag.commit, fixture.c1)
  @debug.assert_eq(by_tag.ref, Some("v1"))
  // Short hex commit ref: full clone + detached checkout.
  let short = fixture.c1[:7].to_owned()
  let by_commit = match
    materialize_repo_source(home, "s-commit", fixture.url, Some(short), limits) {
    Ok(value) => value
    Err(error) => fail("commit clone failed: " + error)
  }
  @debug.assert_eq(by_commit.commit, fixture.c1)
  @debug.assert_eq(by_commit.ref, Some(short))
  check(
    fh_exists(join_path(seed_dir(home, "s-commit"), "a.txt")),
    "commit a.txt",
  )
  check(
    !fh_exists(join_path(seed_dir(home, "s-commit"), "b.txt")),
    "commit clone checks out c1",
  )
  @debug.assert_eq(g_source_rows(home, "s-commit")[0].commit, Some(fixture.c1))
  // Full 40-hex commit works too.
  let full = match
    materialize_repo_source(
      home,
      "s-full",
      fixture.url,
      Some(fixture.c2),
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("full commit clone failed: " + error)
  }
  @debug.assert_eq(full.commit, fixture.c2)
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: clone conflicts, remote failure and oversize seed clean up after themselves" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-clone-errors")
  let fixture = g_fixture(home, "err")
  let limits = FileLimits::default()
  // A session with file facts conflicts.
  match materialize_sources(home, "s-files", [], limits) {
    Ok(_) => ()
    Err(error) => fail("empty files materialize failed: " + error)
  }
  let conflict_files = match
    materialize_repo_source(home, "s-files", fixture.url, None, limits) {
    Ok(_) => fail("repo over files facts should conflict")
    Err(error) => error
  }
  check(is_conflict_error(conflict_files), "files conflict: " + conflict_files)
  // A non-empty seed conflicts.
  fh_write_text_file(join_path(seed_dir(home, "s-seeded"), "existing.txt"), "x")
  let conflict_seed = match
    materialize_repo_source(home, "s-seeded", fixture.url, None, limits) {
    Ok(_) => fail("repo over a non-empty seed should conflict")
    Err(error) => error
  }
  check(is_conflict_error(conflict_seed), "seed conflict: " + conflict_seed)
  // Clone failure: no seed, no rows.
  let missing_url = "file://" + join_path(home, "no-such-repo.git")
  let clone_error = match
    materialize_repo_source(home, "s-missing", missing_url, None, limits) {
    Ok(_) => fail("missing remote should fail")
    Err(error) => error
  }
  check(
    is_git_clone_failure(clone_error),
    "clone failure marker: " + clone_error,
  )
  check(
    clone_error.contains("could not clone repository"),
    "clone failure text: " + clone_error,
  )
  check(!fh_exists(seed_dir(home, "s-missing")), "failed clone leaves no seed")
  @debug.assert_eq(g_facts_mode(home, "s-missing"), None)
  @debug.assert_eq(g_source_rows(home, "s-missing").length(), 0)
  // Invalid ref fails validation before touching the seed.
  let bad_ref = match
    materialize_repo_source(home, "s-badref", fixture.url, Some("-bad"), limits) {
    Ok(_) => fail("invalid ref should fail")
    Err(error) => error
  }
  check(
    bad_ref.has_prefix("invalid repository ref: "),
    "bad ref error: " + bad_ref,
  )
  check(!fh_exists(seed_dir(home, "s-badref")), "bad ref writes no seed")
  // Oversize seed: remove the seed and save no rows.
  let tight = FileLimits::default()
  tight.max_session_source_bytes = 10L
  let too_large = match
    materialize_repo_source(home, "s-big", fixture.url, None, tight) {
    Ok(_) => fail("oversize seed should fail")
    Err(error) => error
  }
  check(is_too_large_error(too_large), "seed too-large marker: " + too_large)
  check(
    too_large.contains("repository seed for session"),
    "seed too-large text: " + too_large,
  )
  check(!fh_exists(seed_dir(home, "s-big")), "oversize seed removed")
  @debug.assert_eq(g_facts_mode(home, "s-big"), None)
  // A second repository on the same session conflicts.
  match materialize_repo_source(home, "s-twice", fixture.url, None, limits) {
    Ok(_) => ()
    Err(error) => fail("first clone failed: " + error)
  }
  let second = match
    materialize_repo_source(home, "s-twice", fixture.url, None, limits) {
    Ok(_) => fail("second repo should conflict")
    Err(error) => error
  }
  check(is_conflict_error(second), "second repo conflict: " + second)
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: a configured token is never stored in sources/DB/sources JSON and file:// still clones" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-token-clone")
  let fixture = g_fixture(home, "tokrepo")
  let old_token = @env.get_env_var("LIMES_GIT_TOKEN")
  @env.set_env_var("LIMES_GIT_TOKEN", "git-secret-sentinel-123")
  defer (match old_token {
    Some(v) => @env.set_env_var("LIMES_GIT_TOKEN", v)
    None => @env.unset_env_var("LIMES_GIT_TOKEN")
  })
  let limits = FileLimits::default()
  let source = match
    materialize_repo_source(home, "s-tok", fixture.url, None, limits) {
    Ok(value) => value
    Err(error) => fail("clone with a token env failed: " + error)
  }
  @debug.assert_eq(source.commit, fixture.c2)
  let rows = g_source_rows(home, "s-tok")
  @debug.assert_eq(rows.length(), 1)
  let row = rows[0]
  let url_text = match row.url {
    Some(v) => v
    None => ""
  }
  let ref_text = match row.ref {
    Some(v) => v
    None => ""
  }
  let serialized = "url=" +
    url_text +
    " original=" +
    row.original_name +
    " title=" +
    row.title +
    " ref=" +
    ref_text
  check(
    !serialized.contains("git-secret-sentinel-123"),
    "token not in source row: " + serialized,
  )
  let sources = match session_sources(home, "s-tok") {
    Ok(value) => value
    Err(error) => fail("session_sources failed: " + error)
  }
  let json_text = sources[0].to_json().stringify()
  check(
    !json_text.contains("git-secret-sentinel-123"),
    "token not in sources JSON: " + json_text,
  )
  // filtered_env (agent/gateway env source) never carries the token.
  check(
    filtered_env().get("LIMES_GIT_TOKEN") is None,
    "filtered_env drops the token",
  )
  cleanup(join_path(home, ".."))
}

// --- projects -------------------------------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "git: project materialization clones the repo and writes project.md on the human channel" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-project")
  let fixture = g_fixture(home, "proj")
  let limits = FileLimits::default()
  let project_id = "prj_" + "1".repeat(24)
  let instructions = "# Project notes\n\nRead SPEC.md first.\n"
  g_insert_project(
    home,
    project_id,
    "Docs project",
    fixture.url,
    Some("feature"),
    instructions,
  )
  let (source, project) = match
    materialize_project_source(home, "s-proj", project_id, limits) {
    Ok(value) => value
    Err(error) => fail("project materialize failed: " + error)
  }
  @debug.assert_eq(project.id, project_id)
  @debug.assert_eq(source.commit, fixture.c1)
  @debug.assert_eq(source.ref, Some("feature"))
  check(fh_exists(join_path(seed_dir(home, "s-proj"), "a.txt")), "project seed")
  let project_md = join_path(human_dir(home, "s-proj"), "project.md")
  check(fh_exists(project_md), "project.md written on the human channel")
  @debug.assert_eq(fh_read_text_file(project_md), instructions)
  assert_stat_mode(join_path(human_dir(home, "s-proj"), "project.md"), "644")
  assert_stat_mode(human_dir(home, "s-proj"), "755")
  @debug.assert_eq(g_facts_mode(home, "s-proj"), Some("repo"))
  // Empty instructions write no project.md; an existing human dir (inbox) is preserved.
  let project_id2 = "prj_" + "2".repeat(24)
  g_insert_project(home, project_id2, "Empty notes", fixture.url, None, "")
  let channel = human_dir(home, "s-proj2")
  fh_mkdir(channel)
  fh_write_text_file(join_path(channel, "inbox.jsonl"), "hello\n")
  match materialize_project_source(home, "s-proj2", project_id2, limits) {
    Ok(_) => ()
    Err(error) => fail("project without notes failed: " + error)
  }
  check(
    !fh_exists(join_path(channel, "project.md")),
    "empty instructions write no project.md",
  )
  @debug.assert_eq(
    fh_read_text_file(join_path(channel, "inbox.jsonl")),
    "hello\n",
  )
  // Missing project is a not-found error and writes nothing.
  let missing = match
    materialize_project_source(
      home,
      "s-noproj",
      "prj_" + "9".repeat(24),
      limits,
    ) {
    Ok(_) => fail("missing project should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing), "missing project marker: " + missing)
  check(missing.contains("project"), "missing project text: " + missing)
  check(
    !fh_exists(seed_dir(home, "s-noproj")),
    "missing project writes no seed",
  )
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: rollback removes the seed, source rows and project.md" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-rollback")
  let fixture = g_fixture(home, "rb")
  let limits = FileLimits::default()
  let project_id = "prj_" + "3".repeat(24)
  g_insert_project(home, project_id, "RB", fixture.url, None, "notes\n")
  match materialize_project_source(home, "s-rb", project_id, limits) {
    Ok(_) => ()
    Err(error) => fail("materialize failed: " + error)
  }
  check(fh_exists(seed_dir(home, "s-rb")), "seed before rollback")
  check(
    fh_exists(join_path(human_dir(home, "s-rb"), "project.md")),
    "project.md before rollback",
  )
  match rollback_repo_source(home, "s-rb") {
    Ok(_) => ()
    Err(error) => fail("rollback failed: " + error)
  }
  check(!fh_exists(seed_dir(home, "s-rb")), "rollback removes the seed")
  check(
    !fh_exists(join_path(human_dir(home, "s-rb"), "project.md")),
    "rollback removes project.md",
  )
  check(
    !fh_exists(human_dir(home, "s-rb")),
    "empty human dir pruned after rollback",
  )
  @debug.assert_eq(g_facts_mode(home, "s-rb"), None)
  @debug.assert_eq(g_source_rows(home, "s-rb").length(), 0)
  cleanup(join_path(home, ".."))
}

// --- push -----------------------------------------------------------------------------

///|
#cfg(not(platform="windows"))
async fn g_push_setup(
  home : String,
  session : String,
  fixture : GitFixture,
) -> String {
  let limits = FileLimits::default()
  match materialize_repo_source(home, session, fixture.url, None, limits) {
    Ok(_) => ()
    Err(error) => fail("setup clone failed: " + error)
  }
  g_work_copy(home, session)
}

///|
#cfg(not(platform="windows"))
async fn g_remote_branch(bare : String, branch : String) -> String? {
  let output = g_run(
    ["rev-parse", "--verify", "refs/heads/" + branch],
    Some(bare),
  )
  if output.exit_code == 0 {
    Some(output.stdout.trim().to_owned())
  } else {
    None
  }
}

///|
#cfg(not(platform="windows"))
async test "git: push commits the work copy as Limes and pushes a default branch without force" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-push-default")
  let fixture = g_fixture(home, "push")
  let session = "s-push"
  let work = g_push_setup(home, session, fixture)
  // The agent edits a tracked file and adds one; the work copy is uncommitted.
  fh_write_text_file(join_path(work, "a.txt"), "one changed\n")
  fh_write_text_file(join_path(work, "new.txt"), "new file\n")
  // An unrelated workspace.diff and the seed must stay untouched.
  fh_write_text_file(
    join_path(ephemeral_dir(home, session), "workspace.diff"),
    "diff stays\n",
  )
  let seed_head = g_stdout(["rev-parse", "HEAD"], Some(seed_dir(home, session)))
  let result = match push_session_branch(home, session, None) {
    Ok(value) => value
    Err(error) => fail("push failed: " + error)
  }
  @debug.assert_eq(result.branch, "limes/" + session)
  check(
    is_git_commit_sha(result.commit),
    "push commit is 40 hex: " + result.commit,
  )
  check(result.commit != fixture.c2, "push commit is new")
  // The bare remote has the branch, commit, files and the Limes author/message.
  @debug.assert_eq(
    g_remote_branch(fixture.bare, result.branch),
    Some(result.commit),
  )
  @debug.assert_eq(
    g_stdout(
      ["show", "refs/heads/" + result.branch + ":new.txt"],
      Some(fixture.bare),
    ),
    "new file",
  )
  @debug.assert_eq(
    g_stdout(
      ["show", "refs/heads/" + result.branch + ":a.txt"],
      Some(fixture.bare),
    ),
    "one changed",
  )
  @debug.assert_eq(
    g_stdout(
      ["log", "-1", "--format=%an|%ae|%s", "refs/heads/" + result.branch],
      Some(fixture.bare),
    ),
    "Limes|agent@localhost|limes: session " + session,
  )
  // The seed and workspace.diff are untouched; the work copy commit is ephemeral.
  @debug.assert_eq(
    g_stdout(["rev-parse", "HEAD"], Some(seed_dir(home, session))),
    seed_head,
  )
  @debug.assert_eq(
    fh_read_text_file(join_path(ephemeral_dir(home, session), "workspace.diff")),
    "diff stays\n",
  )
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: push uses a custom branch, keeps agent commits and honours a custom message base" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-push-custom")
  let fixture = g_fixture(home, "pushcustom")
  let session = "s-custom"
  let work = g_push_setup(home, session, fixture)
  // The agent already committed; push adds no new Limes commit.
  fh_write_text_file(join_path(work, "agent.txt"), "agent work\n")
  g_must(["add", "-A"], Some(work)) |> ignore
  g_must(["commit", "-m", "agent: add work"], Some(work)) |> ignore
  let agent_commit = g_stdout(["rev-parse", "HEAD"], Some(work))
  let result = match push_session_branch(home, session, Some("custom/one")) {
    Ok(value) => value
    Err(error) => fail("push failed: " + error)
  }
  @debug.assert_eq(result.branch, "custom/one")
  @debug.assert_eq(result.commit, agent_commit)
  @debug.assert_eq(
    g_remote_branch(fixture.bare, "custom/one"),
    Some(agent_commit),
  )
  @debug.assert_eq(
    g_stdout(
      ["log", "-1", "--format=%s", "refs/heads/custom/one"],
      Some(fixture.bare),
    ),
    "agent: add work",
  )
  @debug.assert_eq(
    g_stdout(
      ["rev-list", "--count", fixture.c2 + ".." + agent_commit],
      Some(work),
    ),
    "1",
  )
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: push refuses no changes, invalid branches, running or non-repo sessions and missing workdir" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-push-refusals")
  let fixture = g_fixture(home, "pushrefuse")
  let session = "s-refuse"
  let _ = g_push_setup(home, session, fixture)
  // No changes: HEAD already equals the base commit.
  let no_changes = match push_session_branch(home, session, None) {
    Ok(_) => fail("no changes should fail")
    Err(error) => error
  }
  check(is_git_no_changes(no_changes), "no-changes marker: " + no_changes)
  @debug.assert_eq(
    no_changes,
    "no changes to push: session \"s-refuse\" has no commits or working-tree changes beyond " +
    fixture.c2,
  )
  @debug.assert_eq(g_remote_branch(fixture.bare, "limes/s-refuse"), None)
  // Invalid branches.
  for branch in ["-bad", "refs/heads/x", "a..b", ""] {
    let error = match push_session_branch(home, session, Some(branch)) {
      Ok(_) => fail("invalid branch should fail: " + debug_quote(branch))
      Err(error) => error
    }
    check(
      error.has_prefix("invalid branch: "),
      "invalid branch error: " + error,
    )
  }
  // Running session.
  let running = "s-running"
  let running_work = g_push_setup(home, running, fixture)
  fh_write_text_file(join_path(running_work, "a.txt"), "changed\n")
  fh_launch(home, running, false)
  let running_error = match push_session_branch(home, running, None) {
    Ok(_) => fail("running session should fail")
    Err(error) => error
  }
  check(is_git_push_running(running_error), "running marker: " + running_error)
  @debug.assert_eq(
    running_error, "session \"s-running\" is still running: stop it before pushing",
  )
  // Non-repo session (record dir + workdir but no git source).
  fh_mkdir(session_dir_path(home, "s-norepo"))
  fh_mkdir(work_dir(home, "s-norepo"))
  let no_repo = match push_session_branch(home, "s-norepo", None) {
    Ok(_) => fail("non-repo session should fail")
    Err(error) => error
  }
  check(is_git_no_source(no_repo), "no-source marker: " + no_repo)
  @debug.assert_eq(no_repo, "session \"s-norepo\" has no git repository source")
  // Workdir gone (session dir exists, work copy removed).
  let gone = "s-gone"
  match
    materialize_repo_source(
      home,
      gone,
      fixture.url,
      None,
      FileLimits::default(),
    ) {
    Ok(_) => ()
    Err(error) => fail("materialize failed: " + error)
  }
  fh_mkdir(session_dir_path(home, gone))
  let gone_error = match push_session_branch(home, gone, None) {
    Ok(_) => fail("missing workdir should fail")
    Err(error) => error
  }
  check(is_git_workdir_gone(gone_error), "workdir-gone marker: " + gone_error)
  @debug.assert_eq(
    gone_error, "the working copy for session \"s-gone\" is gone; nothing to push",
  )
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "git: push failures never force, redact the token and leave the remote alone" {
  git_lock()
  defer git_unlock()
  let home = fh_home("git-push-failures")
  let fixture = g_fixture(home, "pushfail")
  let session = "s-fail"
  let work = g_push_setup(home, session, fixture)
  fh_write_text_file(join_path(work, "a.txt"), "changed\n")
  // Make the remote branch diverge: push a different commit (a sibling of c2) to the
  // target branch so a non-force push from the work copy is rejected (no force push in
  // P1b).
  g_must(["checkout", "-b", "other-branch"], Some(fixture.work)) |> ignore
  fh_write_text_file(join_path(fixture.work, "other.txt"), "other\n")
  g_must(["add", "-A"], Some(fixture.work)) |> ignore
  g_must(["commit", "-m", "unrelated"], Some(fixture.work)) |> ignore
  let other = g_stdout(["rev-parse", "HEAD"], Some(fixture.work))
  g_must(
    ["push", fixture.bare, "other-branch:refs/heads/limes/" + session],
    Some(fixture.work),
  )
  |> ignore
  g_must(["checkout", "main"], Some(fixture.work)) |> ignore
  let token_old = @env.get_env_var("LIMES_GIT_TOKEN")
  @env.set_env_var("LIMES_GIT_TOKEN", "push-secret-sentinel-456")
  defer (match token_old {
    Some(v) => @env.set_env_var("LIMES_GIT_TOKEN", v)
    None => @env.unset_env_var("LIMES_GIT_TOKEN")
  })
  let rejected = match push_session_branch(home, session, None) {
    Ok(_) => fail("non-fast-forward push must fail without force")
    Err(error) => error
  }
  check(is_git_push_failure(rejected), "push failure marker: " + rejected)
  check(
    rejected.has_prefix("push failed for branch \"limes/s-fail\": "),
    "push failure text: " + rejected,
  )
  check(
    !rejected.contains("push-secret-sentinel-456"),
    "push error is redacted: " + rejected,
  )
  @debug.assert_eq(
    g_remote_branch(fixture.bare, "limes/" + session),
    Some(other),
    msg="non-force push leaves the remote ref unchanged",
  )
  // A remote that disappeared fails the same way.
  let gone_session = "s-remote-gone"
  let gone_work = g_push_setup(home, gone_session, fixture)
  fh_write_text_file(join_path(gone_work, "a.txt"), "changed\n")
  let gone_fixture = g_fixture(home, "to-delete")
  let temp_session = "s-temp"
  let temp_work = g_push_setup(home, temp_session, gone_fixture)
  fh_write_text_file(join_path(temp_work, "a.txt"), "changed\n")
  @fs.remove(gone_fixture.bare, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  let remote_gone = match push_session_branch(home, temp_session, None) {
    Ok(_) => fail("push to a removed remote should fail")
    Err(error) => error
  }
  check(is_git_push_failure(remote_gone), "remote-gone marker: " + remote_gone)
  check(
    !remote_gone.contains("push-secret-sentinel-456"),
    "remote-gone error is redacted: " + remote_gone,
  )
  @debug.assert_eq(
    g_remote_branch(fixture.bare, "limes/" + gone_session),
    None,
    msg="no branch is created when nothing is pushed",
  )
  cleanup(join_path(home, ".."))
}
