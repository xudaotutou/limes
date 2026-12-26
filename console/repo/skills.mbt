///|
/// Git-imported skill persistence (ADR 0035).
///
/// `console/server/registries.mbt` and `console/launcher/skills.mbt` read and write
/// `skills` rows through these functions; `console/db` keeps the SQL adapter and its row
/// type. This module does no filesystem work, spawn or secret handling: the skill bytes
/// stay under `<home>/skills/` and are managed by `console/launcher/skills.mbt`.

///|
/// One imported skill row in the repository's own vocabulary, detached from the SQLite
/// adapter's row type. `source` is `"git"`; `source_ref` is the requested ref or `None`;
/// `commit` is the resolved 40-hex commit; `manifest_sha256` is the digest of the imported
/// skill directory's `SKILL.md`.
pub(all) struct SkillRecord {
  name : String
  description : String
  source : String
  source_url : String
  source_ref : String?
  commit : String
  manifest_sha256 : String
  enabled : Bool
  created_at : Int64
  updated_at : Int64
}

///|
fn skill_record_from_row(row : @db.SkillRow) -> SkillRecord {
  {
    name: row.name,
    description: row.description,
    source: row.source,
    source_url: row.source_url,
    source_ref: row.source_ref,
    commit: row.commit,
    manifest_sha256: row.manifest_sha256,
    enabled: row.enabled,
    created_at: row.created_at,
    updated_at: row.updated_at,
  }
}

///|
fn skill_row_from_record(record : SkillRecord) -> @db.SkillRow {
  {
    name: record.name,
    description: record.description,
    source: record.source,
    source_url: record.source_url,
    source_ref: record.source_ref,
    commit: record.commit,
    manifest_sha256: record.manifest_sha256,
    enabled: record.enabled,
    created_at: record.created_at,
    updated_at: record.updated_at,
  }
}

///|
/// All imported skills, ordered by name. Keeps the SQL adapter's error text.
pub fn list_skills(home : String) -> Result[Array[SkillRecord], String] {
  match @db.list_skills(home) {
    Ok(rows) => {
      let records : Array[SkillRecord] = []
      for row in rows {
        records.push(skill_record_from_row(row))
      }
      Ok(records)
    }
    Err(error) => Err(error)
  }
}

///|
/// One skill by name, or `None`. Keeps the SQL adapter's error text.
pub fn get_skill(home : String, name : String) -> Result[SkillRecord?, String] {
  match @db.get_skill(home, name) {
    Ok(Some(row)) => Ok(Some(skill_record_from_row(row)))
    Ok(None) => Ok(None)
    Err(error) => Err(error)
  }
}

///|
/// Insert or update one skill and return the stored record. A re-import of the same name
/// keeps the original `created_at` and replaces the mutable metadata, matching "a re-import
/// replaces the same name". Validation and error text stay in the SQL adapter.
pub fn upsert_skill(
  home : String,
  record : SkillRecord,
) -> Result[SkillRecord, String] {
  match @db.upsert_skill(home, skill_row_from_record(record)) {
    Ok(row) => Ok(skill_record_from_row(row))
    Err(error) => Err(error)
  }
}

///|
/// Delete a skill row by name. Returns `false` when it was already missing; removing the
/// skill directory and writing the audit row are the caller's job.
pub fn delete_skill(home : String, name : String) -> Result[Bool, String] {
  match @db.delete_skill(home, name) {
    Ok(deleted) => Ok(deleted)
    Err(error) => Err(error)
  }
}
