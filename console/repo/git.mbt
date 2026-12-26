///|
/// Git repository-source persistence (P1b, ADR 0031): the `repo`-mode source facts that
/// guard and record a cloned repository seed, and the rollback delete.
///
/// These are the git-facing entry points `console/launcher/git.mbt` calls; the SQL work and
/// `sources` row mapping live in `files.mbt`. Raw SQL adapter errors are returned unchanged
/// and the launcher adds its context messages. The repository seed bytes and `.git`
/// directory stay files owned by `console/launcher`.

///|
/// The recorded file-facts mode for a session (`None` when it has no `file_sessions` row),
/// used to refuse a second source before cloning.
pub fn read_repo_source_mode(
  home : String,
  session : String,
) -> Result[String?, String] {
  file_facts_mode(home, session)
}

///|
/// Save the single git source row for a repository session in one transaction, setting
/// `file_sessions.mode = "repo"`.
pub fn save_repo_source(
  home : String,
  session : String,
  source : SourceRecord,
) -> Result[Unit, String] {
  save_sources(home, session, "repo", [source])
}

///|
/// Remove a session's repository `sources` row and `file_sessions` row (rollback after a
/// failed clone, a failed `project.md` write or a failed launch). Missing rows are ignored.
pub fn remove_git_source_facts(
  home : String,
  session : String,
) -> Result[Unit, String] {
  delete_sources(home, session)
}
