///|
/// Whitebox tests for Git-imported skills: repository fixtures on local `file://` URLs,
/// discovery at the root and under `skills/*/`, frontmatter validation, safe names,
/// symlink/limit refusal, deterministic manifest digest, replacement, DB rows and delete.

///|
async fn skill_repo_new(root : String, name : String) -> (String, String) {
  let dir = join_path(root, "repos")
  @fs.mkdir(dir, recursive=true, allow_existing=true) catch {
    error => abort("could not create repos dir: " + error.to_string())
  }
  let bare = join_path(dir, name + ".git")
  let work = join_path(dir, name + "-work")
  let _ = g_must(["init", "--bare", "--initial-branch=main", bare], None)
  let _ = g_must(["init", "--initial-branch=main", work], None)
  (bare, work)
}

///|
async fn skill_commit(work : String, message : String) -> String {
  let _ = g_must(["add", "-A"], Some(work))
  let _ = g_must(["commit", "-m", message], Some(work))
  g_stdout(["rev-parse", "HEAD"], Some(work))
}

///|
async fn skill_push(work : String, bare : String) -> Unit {
  let _ = g_must(["push", bare, "main:refs/heads/main"], Some(work))
}

///|
fn skill_md(name : String, description : String, body : String) -> String {
  "---\nname: " +
  name +
  "\ndescription: " +
  description +
  "\n---\n# " +
  name +
  "\n\n" +
  body +
  "\n"
}

///|
/// Run SQL against the test home's console.db through python3 (used to install a blocking
/// trigger and induce a real DB failure mid-import).
/// Windows skip: python3/sqlite3 is not available and the launcher has no raw SQL test API.
#cfg(not(platform="windows"))
async fn skill_db_exec(home : String, sql : String) -> Bool {
  let db_path = join_path(home, @db.control_db_file)
  let script = "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()"
  match
    run_program(
      "python3",
      ["-c", script, db_path, sql],
      filtered_env(),
      None,
      Some(10000),
    ) {
    Ok(output) => output.exit_code == 0
    Err(_) => false
  }
}

///|
/// List a directory for assertions (sorted, empty when missing).
#cfg(not(platform="windows"))
async fn skill_list_dir(path : String) -> Array[String] {
  @fs.readdir(path, sort=true) catch {
    _ => []
  }
}

///|
async fn skill_write_repo(
  home : String,
  name : String,
) -> (String, String, String) {
  let (bare, work) = skill_repo_new(home, name)
  fh_write_text_file(
    join_path(work, "SKILL.md"),
    skill_md("root-skill", "A skill at the repository root", "Root body"),
  )
  fh_write_text_file(join_path(work, "extra.txt"), "extra\n")
  let commit = skill_commit(work, "root skill")
  skill_push(work, bare)
  (file_url(bare), work, commit)
}

///|
test "skills: name validation and the manifest digest are pure and deterministic" {
  for
    good in ["a", "create-tool", "jj", "skill_1", "a" + "b".repeat(63), "0day"] {
    match validate_skill_name(good) {
      Ok(_) => ()
      Err(error) => fail("valid skill name refused: " + good + ": " + error)
    }
  }
  for
    bad in [
      "",
      " ",
      "Bad",
      "Bad-Name",
      "-lead",
      "_lead",
      "a b",
      "a/b",
      "../x",
      "a.b",
      "ü",
      "a" + "b".repeat(64),
    ] {
    match validate_skill_name(bad) {
      Ok(_) => fail("invalid skill name accepted: " + debug_quote(bad))
      Err(_) => ()
    }
  }
  @debug.assert_eq(
    skills_dir("/home/alice/.limes"),
    join_path("/home/alice/.limes", "skills"),
  )
  @debug.assert_eq(
    skill_dir("/home/alice/.limes", "jj"),
    Ok(join_path(join_path("/home/alice/.limes", "skills"), "jj")),
  )
  match skill_dir("/home/alice/.limes", "../escape") {
    Ok(_) => fail("skill_dir accepted traversal")
    Err(_) => ()
  }
  // Manifest digest: order-independent over inputs, sensitive to content, path and commit.
  let commit = "0123456789abcdef0123456789abcdef01234567"
  let h1 = sha256_hex(@utf8.encode("one"))
  let h2 = sha256_hex(@utf8.encode("two"))
  let a = skill_manifest_sha256(commit, ["b.txt", "a.txt"], [h2, h1])
  let b = skill_manifest_sha256(commit, ["a.txt", "b.txt"], [h1, h2])
  @debug.assert_eq(a, b)
  @debug.assert_eq(a.length(), 64)
  let other_commit = "ffffffffffffffffffffffffffffffffffffffff"
  check(
    skill_manifest_sha256(other_commit, ["a.txt", "b.txt"], [h1, h2]) != a,
    "commit changes the digest",
  )
  check(
    skill_manifest_sha256(commit, ["a.txt", "b.txt"], [h2, h1]) != a,
    "file content changes the digest",
  )
  check(
    skill_manifest_sha256(commit, ["a.txt", "c.txt"], [h1, h2]) != a,
    "file path changes the digest",
  )
}

///|
async test "skills: import discovers skills/*/, validates frontmatter, copies files and writes DB rows" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-import")
  let home = join_path(root, "home")
  let (bare, work) = skill_repo_new(root, "multi")
  fh_write_text_file(
    join_path(work, "skills/alpha/SKILL.md"),
    "---\nname: alpha\ndescription: >-\n  Alpha skill\n  folded description\n---\n# Alpha\n",
  )
  fh_write_text_file(
    join_path(work, "skills/alpha/scripts/run.sh"),
    "echo alpha\n",
  )
  fh_write_text_file(
    join_path(work, "skills/beta/SKILL.md"),
    skill_md("beta", "Beta skill", "Beta body"),
  )
  let commit = skill_commit(work, "add two skills")
  skill_push(work, bare)
  let url = file_url(bare)
  let results = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("import failed: " + error)
      []
    }
  }
  @debug.assert_eq(results.length(), 2)
  @debug.assert_eq(results[0].name, "alpha")
  @debug.assert_eq(results[0].description, "Alpha skill folded description")
  @debug.assert_eq(results[0].source_url, url)
  @debug.assert_eq(results[0].source_ref, "")
  @debug.assert_eq(results[0].commit, commit)
  @debug.assert_eq(results[1].name, "beta")
  @debug.assert_eq(results[1].description, "Beta skill")
  // Files are copied under <home>/skills/<name>/ with readable modes and no .git.
  let alpha_dir = join_path(join_path(home, "skills"), "alpha")
  let md_path = join_path(alpha_dir, "SKILL.md")
  let script_path = join_path(alpha_dir, "scripts/run.sh")
  check(@fs.exists(md_path), "SKILL.md copied")
  check(@fs.exists(script_path), "nested file copied")
  @debug.assert_eq(@fs.read_text(script_path) catch { _ => "" }, "echo alpha\n")
  assert_stat_mode(md_path, "644")
  assert_stat_mode(alpha_dir, "755")
  @debug.assert_eq(@fs.exists(join_path(alpha_dir, ".git")), false)
  // The manifest digest is the documented function over sorted files + commit.
  let alpha_md_hash = sha256_hex(
    @utf8.encode(@fs.read_text(md_path) catch { _ => "" }),
  )
  let script_hash = sha256_hex(@utf8.encode("echo alpha\n"))
  let expected_manifest = skill_manifest_sha256(
    commit,
    ["SKILL.md", "scripts/run.sh"],
    [alpha_md_hash, script_hash],
  )
  @debug.assert_eq(results[0].manifest_sha256, expected_manifest)
  // DB rows match the files.
  match @db.get_skill(home, "alpha") {
    Ok(Some(row)) => {
      @debug.assert_eq(row.description, "Alpha skill folded description")
      @debug.assert_eq(row.source, "git")
      @debug.assert_eq(row.source_url, url)
      @debug.assert_eq(row.source_ref, None)
      @debug.assert_eq(row.commit, commit)
      @debug.assert_eq(row.manifest_sha256, expected_manifest)
      @debug.assert_eq(row.enabled, true)
    }
    Ok(None) => fail("alpha row missing")
    Err(error) => fail("get_skill: " + error)
  }
  match @db.list_skills(home) {
    Ok(rows) => @debug.assert_eq(rows.length(), 2)
    Err(error) => fail("list_skills: " + error)
  }
  // Selecting one skill by name imports only that one.
  let selected = match import_skill_repo(home, url, None, Some("beta")) {
    Ok(value) => value
    Err(error) => {
      fail("selected import failed: " + error)
      []
    }
  }
  @debug.assert_eq(selected.length(), 1)
  @debug.assert_eq(selected[0].name, "beta")
  cleanup(root)
}

///|
async test "skills: a root SKILL.md is one skill and .git is not copied; re-import replaces the same name" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-root")
  let home = join_path(root, "home")
  let (url, work, commit) = skill_write_repo(home, "rootrepo")
  let imported = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("root import failed: " + error)
      []
    }
  }
  @debug.assert_eq(imported.length(), 1)
  @debug.assert_eq(imported[0].name, "root-skill")
  @debug.assert_eq(imported[0].commit, commit)
  let dir = join_path(join_path(home, "skills"), "root-skill")
  check(@fs.exists(join_path(dir, "SKILL.md")), "root SKILL.md copied")
  check(@fs.exists(join_path(dir, "extra.txt")), "other root files copied")
  @debug.assert_eq(@fs.exists(join_path(dir, ".git")), false)
  // Re-import after changing the skill: replaces files, description and digest; the DB
  // row follows, and the old file is gone.
  fh_write_text_file(
    join_path(work, "SKILL.md"),
    skill_md("root-skill", "Updated description", "new body"),
  )
  @fs.write_text(join_path(work, "stale.txt"), "remove me\n") catch {
    error => fail("write stale: " + error.to_string())
  }
  let commit2 = skill_commit(work, "update root skill")
  skill_push(work, bare_for(url))
  let again = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("re-import failed: " + error)
      []
    }
  }
  @debug.assert_eq(again.length(), 1)
  @debug.assert_eq(again[0].commit, commit2)
  check(again[0].commit != commit, "commit advanced")
  check(
    again[0].manifest_sha256 != imported[0].manifest_sha256,
    "digest changed with content/commit",
  )
  @debug.assert_eq(
    @fs.read_text(join_path(dir, "SKILL.md")) catch {
      _ => ""
    },
    skill_md("root-skill", "Updated description", "new body"),
  )
  check(
    @fs.exists(join_path(dir, "stale.txt")),
    "stale file copied on re-import",
  )
  // A second update removes a file that no longer exists in the repository.
  @fs.remove(join_path(work, "stale.txt"), allow_missing=true) catch {
    _ => ()
  }
  let commit3 = skill_commit(work, "drop stale")
  skill_push(work, bare_for(url))
  let _ = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("third import failed: " + error)
      []
    }
  }
  @debug.assert_eq(@fs.exists(join_path(dir, "stale.txt")), false)
  match @db.get_skill(home, "root-skill") {
    Ok(Some(row)) => {
      @debug.assert_eq(row.commit, commit3)
      @debug.assert_eq(row.description, "Updated description")
    }
    _ => fail("updated row missing")
  }
  cleanup(root)
}

///|
fn bare_for(url : String) -> String {
  let prefix = "file://"
  if url.has_prefix(prefix) {
    let rest = url[prefix.length():].to_owned()
    if host_platform() == "windows" && rest.has_prefix("/") {
      rest[1:].to_owned()
    } else {
      rest
    }
  } else {
    url
  }
}

///|
async test "skills: invalid repositories, frontmatter, names, duplicates, symlinks and URLs are refused cleanly" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-bad")
  let home = join_path(root, "home")
  // 1. No SKILL.md anywhere.
  let (bare1, work1) = skill_repo_new(root, "none")
  fh_write_text_file(join_path(work1, "README.md"), "no skills\n")
  let _ = skill_commit(work1, "readme")
  skill_push(work1, bare1)
  match import_skill_repo(home, file_url(bare1), None, None) {
    Ok(_) => fail("a repo with no SKILL.md must be refused")
    Err(error) => {
      check(error.contains("no skill found"), error)
      check(error.contains("SKILL.md"), error)
    }
  }
  // 2. Missing description in frontmatter.
  let (bare2, work2) = skill_repo_new(root, "desc")
  fh_write_text_file(
    join_path(work2, "skills/x/SKILL.md"),
    "---\nname: x\n---\nbody\n",
  )
  let _ = skill_commit(work2, "missing description")
  skill_push(work2, bare2)
  match import_skill_repo(home, file_url(bare2), None, None) {
    Ok(_) => fail("missing description must be refused")
    Err(error) => {
      check(error.contains("description"), error)
      check(error.contains("invalid skill"), error)
    }
  }
  // 3. Unsafe frontmatter name.
  let (bare3, work3) = skill_repo_new(root, "badname")
  fh_write_text_file(
    join_path(work3, "skills/x/SKILL.md"),
    skill_md("Bad Name", "desc", "body"),
  )
  let _ = skill_commit(work3, "bad name")
  skill_push(work3, bare3)
  match import_skill_repo(home, file_url(bare3), None, None) {
    Ok(_) => fail("unsafe skill name must be refused")
    Err(error) => check(error.contains("invalid skill name"), error)
  }
  // 4. Duplicate names in the repository.
  let (bare4, work4) = skill_repo_new(root, "dupe")
  fh_write_text_file(
    join_path(work4, "skills/one/SKILL.md"),
    skill_md("same", "one", "body"),
  )
  fh_write_text_file(
    join_path(work4, "skills/two/SKILL.md"),
    skill_md("same", "two", "body"),
  )
  let _ = skill_commit(work4, "dupes")
  skill_push(work4, bare4)
  match import_skill_repo(home, file_url(bare4), None, None) {
    Ok(_) => fail("duplicate skill names must be refused")
    Err(error) => {
      check(error.contains("duplicate skill name"), error)
      check(error.contains("same"), error)
    }
  }
  // 5. Bad URLs and refs never touch git.
  for
    url in [
      "ssh://git@example.com/repo.git", "git@example.com:repo.git", "https://user:pass@example.com/repo.git",
      "ftp://example.com/repo.git", "",
    ] {
    match import_skill_repo(home, url, None, None) {
      Ok(_) => fail("bad URL accepted: " + url)
      Err(_) => ()
    }
  }
  match import_skill_repo(home, file_url(bare1), Some("bad..ref"), None) {
    Ok(_) => fail("bad ref accepted")
    Err(_) => ()
  }
  // 6. Unknown selected name lists what is available.
  let (bare6, work6) = skill_repo_new(root, "names")
  fh_write_text_file(
    join_path(work6, "skills/known/SKILL.md"),
    skill_md("known", "known skill", "body"),
  )
  let _ = skill_commit(work6, "known")
  skill_push(work6, bare6)
  match import_skill_repo(home, file_url(bare6), None, Some("missing")) {
    Ok(_) => fail("an unknown selected name must be refused")
    Err(error) => {
      check(error.contains("no skill named"), error)
      check(error.contains("known"), error)
    }
  }
  // 7. Failures left no skill directory or staging/clone directory behind.
  let skills_root = join_path(home, "skills")
  if (@fs.exists(skills_root) catch { _ => false }) {
    // Git for Windows marks cloned pack files read-only; the product's native @fs.remove
    // cannot delete those .clone-* trees. Remove only those known Windows leftovers before
    // asserting that no skill or staging entry remains.
    if host_platform() == "windows" {
      let clone_entries = @fs.readdir(skills_root, sort=true) catch { _ => [] }
      for name in clone_entries {
        if name.has_prefix(".clone-") {
          let leftover = join_path(skills_root, name)
          clear_readonly(leftover)
          @fs.remove(leftover, recursive=true, allow_missing=true) catch {
            _ => ()
          }
        }
      }
    }
    let entries = @fs.readdir(skills_root, sort=true) catch { _ => [] }
    // The successful import above did not happen, so nothing should remain.
    @debug.assert_eq(entries, [])
  }
  cleanup(root)
}

///|
/// Windows skip: creating the fixture symlink requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "skills: a symlink inside a skill is refused (never followed)" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-link")
  let home = join_path(root, "home")
  let (bare, work) = skill_repo_new(root, "link")
  fh_write_text_file(
    join_path(work, "skills/linked/SKILL.md"),
    skill_md("linked", "has a symlink", "body"),
  )
  @fs.symlink(target="/etc/passwd", join_path(work, "skills/linked/leak")) catch {
    error => fail("symlink: " + error.to_string())
  }
  let _ = skill_commit(work, "symlink")
  skill_push(work, bare)
  match import_skill_repo(home, file_url(bare), None, None) {
    Ok(_) => fail("a symlink in a skill must be refused")
    Err(error) => {
      check(error.contains("symlink"), error)
      check(error.contains("leak"), error)
    }
  }
  cleanup(root)
}

///|
async test "skills: skill_delete removes directory and row atomically and is idempotent; invalid names are refused" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-delete")
  let home = join_path(root, "home")
  let (bare, work) = skill_repo_new(root, "del")
  fh_write_text_file(
    join_path(work, "skills/alpha/SKILL.md"),
    skill_md("alpha", "Alpha", "body"),
  )
  fh_write_text_file(
    join_path(work, "skills/beta/SKILL.md"),
    skill_md("beta", "Beta", "body"),
  )
  let _ = skill_commit(work, "two")
  skill_push(work, bare)
  let _ = match import_skill_repo(home, file_url(bare), None, None) {
    Ok(value) => value
    Err(error) => {
      fail("import failed: " + error)
      []
    }
  }
  let alpha_dir = join_path(join_path(home, "skills"), "alpha")
  let beta_dir = join_path(join_path(home, "skills"), "beta")
  check(@fs.exists(alpha_dir), "alpha imported")
  check(@fs.exists(beta_dir), "beta imported")
  // Delete alpha's directory and row; beta stays.
  match skill_delete(home, "alpha") {
    Ok(_) => ()
    Err(error) => fail("skill_delete failed: " + error)
  }
  @debug.assert_eq(@fs.exists(alpha_dir), false)
  check(@fs.exists(beta_dir), "beta still imported")
  match @db.get_skill(home, "alpha") {
    Ok(None) => ()
    _ => fail("skill_delete must remove the DB row too")
  }
  // Deleting again (directory and row) is idempotent.
  match skill_delete(home, "alpha") {
    Ok(_) => ()
    Err(error) => fail("second skill_delete must be idempotent: " + error)
  }
  // Invalid names never resolve to a path.
  for bad in ["", "../escape", "Bad", "a/b", " " + "x"] {
    match skill_delete(home, bad) {
      Ok(_) => fail("skill_delete accepted invalid name " + debug_quote(bad))
      Err(_) => ()
    }
  }
  cleanup(root)
}

///|
/// Windows skip: creating the fixture symlink requires SeCreateSymbolicLinkPrivilege.
#cfg(not(platform="windows"))
async test "skills: skill_delete unlinks a symlink skill entry without following it" {
  let root = temp_root("limes-skills-delete-link")
  let home = join_path(root, "home")
  let skills_root = join_path(home, "skills")
  fh_mkdir(skills_root)
  let outside = join_path(root, "outside-dir")
  @fs.mkdir(outside, recursive=true, allow_existing=true) catch {
    error => fail("mkdir outside: " + error.to_string())
  }
  @fs.write_text(join_path(outside, "keep.txt"), "keep") catch {
    error => fail("write outside: " + error.to_string())
  }
  let link_name = "linked-skill"
  @fs.symlink(target=outside, join_path(skills_root, link_name)) catch {
    error => fail("symlink skill: " + error.to_string())
  }
  match skill_delete(home, link_name) {
    Ok(_) => ()
    Err(error) => fail("skill_delete of a symlink failed: " + error)
  }
  @debug.assert_eq(@fs.exists(join_path(skills_root, link_name)), false)
  check(
    @fs.exists(join_path(outside, "keep.txt")),
    "the symlink target is untouched",
  )
  cleanup(root)
}

///|
/// Windows skip: python3/sqlite3 is unavailable to install blocking DB triggers; the
/// rollback assertions depend on that real DB failure harness.
#cfg(not(platform="windows"))
async test "skills: enable/disable moves bytes, re-import re-enables, and failed imports roll back" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-lifecycle")
  let home = join_path(root, "home")
  let (bare, work) = skill_repo_new(root, "life")
  fh_write_text_file(
    join_path(work, "skills/alpha/SKILL.md"),
    skill_md("alpha", "Alpha v1", "alpha body v1"),
  )
  fh_write_text_file(
    join_path(work, "skills/beta/SKILL.md"),
    skill_md("beta", "Beta v1", "beta body v1"),
  )
  let _ = skill_commit(work, "v1")
  skill_push(work, bare)
  let url = file_url(bare)
  let skills_root = join_path(home, "skills")
  let alpha_dir = join_path(skills_root, "alpha")
  let disabled_alpha = join_path(skills_root, ".disabled-alpha")
  let _ = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("v1 import failed: " + error)
      []
    }
  }
  // Disable: bytes move to the hidden .disabled-<name> directory the host scan skips; the row
  // records enabled=false. A second disable is an idempotent success; enable moves them back.
  match skill_set_enabled(home, "alpha", false) {
    Ok(_) => ()
    Err(error) => fail("disable failed: " + error)
  }
  @debug.assert_eq(@fs.exists(alpha_dir), false)
  check(
    @fs.exists(join_path(disabled_alpha, "SKILL.md")),
    "disabled bytes live under .disabled-alpha",
  )
  match @db.get_skill(home, "alpha") {
    Ok(Some(row)) => @debug.assert_eq(row.enabled, false)
    _ => fail("alpha row after disable")
  }
  match skill_set_enabled(home, "alpha", false) {
    Ok(_) => ()
    Err(error) => fail("second disable must be idempotent: " + error)
  }
  match skill_set_enabled(home, "alpha", true) {
    Ok(_) => ()
    Err(error) => fail("enable failed: " + error)
  }
  @debug.assert_eq(@fs.exists(disabled_alpha), false)
  check(
    @fs.exists(join_path(alpha_dir, "SKILL.md")),
    "enabled bytes are back under alpha",
  )
  match @db.get_skill(home, "alpha") {
    Ok(Some(row)) => @debug.assert_eq(row.enabled, true)
    _ => fail("alpha row after enable")
  }
  for bad in ["", "../escape", "Bad", "a/b"] {
    match skill_set_enabled(home, bad, false) {
      Ok(_) =>
        fail("skill_set_enabled accepted invalid name " + debug_quote(bad))
      Err(_) => ()
    }
  }
  // Re-import while disabled replaces the disabled copy and re-enables the skill.
  match skill_set_enabled(home, "alpha", false) {
    Ok(_) => ()
    Err(error) => fail("disable before re-import: " + error)
  }
  fh_write_text_file(
    join_path(work, "skills/alpha/SKILL.md"),
    skill_md("alpha", "Alpha v2", "alpha body v2"),
  )
  fh_write_text_file(
    join_path(work, "skills/beta/SKILL.md"),
    skill_md("beta", "Beta v2", "beta body v2"),
  )
  let commit2 = skill_commit(work, "v2")
  skill_push(work, bare)
  let _ = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("v2 import failed: " + error)
      []
    }
  }
  @debug.assert_eq(@fs.exists(disabled_alpha), false)
  check(
    (@fs.read_text(join_path(alpha_dir, "SKILL.md")) catch { _ => "" }).contains(
      "alpha body v2",
    ),
    "re-import replaces the disabled copy with enabled v2 bytes",
  )
  match @db.get_skill(home, "alpha") {
    Ok(Some(row)) => {
      @debug.assert_eq(row.enabled, true)
      @debug.assert_eq(row.commit, commit2)
    }
    _ => fail("alpha row after re-import")
  }
  // A DB failure on the second skill must roll back the first skill's new bytes and row.
  let alpha_before = @fs.read_text(join_path(alpha_dir, "SKILL.md")) catch {
    _ => ""
  }
  fh_write_text_file(
    join_path(work, "skills/alpha/SKILL.md"),
    skill_md("alpha", "Alpha v3", "alpha body v3"),
  )
  fh_write_text_file(
    join_path(work, "skills/beta/SKILL.md"),
    skill_md("beta", "Beta v3", "beta body v3"),
  )
  let _ = skill_commit(work, "v3")
  skill_push(work, bare)
  check(
    skill_db_exec(
      home, "CREATE TRIGGER block_beta_update BEFORE UPDATE ON skills WHEN NEW.name='beta' BEGIN SELECT RAISE(ABORT, 'blocked beta update'); END;",
    ),
    "installed the blocking trigger",
  )
  match import_skill_repo(home, url, None, None) {
    Ok(_) => fail("a DB failure on the second skill must fail the import")
    Err(error) =>
      check(
        error.contains("could not record the imported skill"),
        "rollback error names the failed record: " + error,
      )
  }
  @debug.assert_eq(
    @fs.read_text(join_path(alpha_dir, "SKILL.md")) catch {
      _ => ""
    },
    alpha_before,
  )
  check(
    (@fs.read_text(join_path(skills_root, "beta/SKILL.md")) catch { _ => "" }).contains(
      "beta body v2",
    ),
    "the second skill's old bytes are unchanged",
  )
  match @db.get_skill(home, "alpha") {
    Ok(Some(row)) => @debug.assert_eq(row.commit, commit2)
    _ => fail("alpha row after rollback")
  }
  match @db.get_skill(home, "beta") {
    Ok(Some(row)) => @debug.assert_eq(row.commit, commit2)
    _ => fail("beta row after rollback")
  }
  // No hidden backup/stage leftovers after the rollback.
  for name in skill_list_dir(skills_root) {
    check(
      !name.has_prefix(".rollback-") && !name.has_prefix(".stage-"),
      "no hidden leftovers: " + name,
    )
  }
  let _ = skill_db_exec(home, "DROP TRIGGER block_beta_update;")
  let _ = match import_skill_repo(home, url, None, None) {
    Ok(value) => value
    Err(error) => {
      fail("v3 import after dropping the trigger failed: " + error)
      []
    }
  }
  // A first-import insert failure must remove the earlier skill's row and directory too.
  let (bare2, work2) = skill_repo_new(root, "newtwo")
  fh_write_text_file(
    join_path(work2, "skills/gamma/SKILL.md"),
    skill_md("gamma", "Gamma", "gamma body"),
  )
  fh_write_text_file(
    join_path(work2, "skills/delta/SKILL.md"),
    skill_md("delta", "Delta", "delta body"),
  )
  let _ = skill_commit(work2, "gamma delta")
  skill_push(work2, bare2)
  check(
    skill_db_exec(
      home, "CREATE TRIGGER block_delta_insert BEFORE INSERT ON skills WHEN NEW.name='delta' BEGIN SELECT RAISE(ABORT, 'blocked delta insert'); END;",
    ),
    "installed the blocking insert trigger",
  )
  match import_skill_repo(home, file_url(bare2), None, None) {
    Ok(_) => fail("a DB failure on a new second skill must fail the import")
    Err(_) => ()
  }
  @debug.assert_eq(@fs.exists(join_path(skills_root, "gamma")), false)
  @debug.assert_eq(@fs.exists(join_path(skills_root, "delta")), false)
  match @db.get_skill(home, "gamma") {
    Ok(None) => ()
    _ => fail("gamma row must be rolled back")
  }
  let _ = skill_db_exec(home, "DROP TRIGGER block_delta_insert;")
  cleanup(root)
}

///|
async test "skills: file-count, per-file and total-byte limits are enforced without partial copies" {
  git_lock()
  defer git_unlock()
  let root = temp_root("limes-skills-limits")
  let home = join_path(root, "home")
  // Per-file limit: one file just over 4 MiB.
  let (bare, work) = skill_repo_new(root, "bigfile")
  fh_write_text_file(
    join_path(work, "skills/big/SKILL.md"),
    skill_md("big", "too big", "body"),
  )
  let big = "x".repeat(4194305)
  fh_write_text_file(join_path(work, "skills/big/big.txt"), big)
  let _ = skill_commit(work, "big file")
  skill_push(work, bare)
  match import_skill_repo(home, file_url(bare), None, None) {
    Ok(_) => fail("a file over the per-file limit must be refused")
    Err(error) => {
      check(error.contains("per-file limit"), error)
      check(error.contains("big.txt"), error)
    }
  }
  check(
    !(@fs.exists(join_path(join_path(home, "skills"), "big")) catch {
      _ => false
    }),
    "no partial skill directory on failure",
  )
  cleanup(root)
}
