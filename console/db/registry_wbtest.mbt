///|
/// Whitebox tests for the schema v5+ person-managed registries (ADR 0035): providers and
/// defaults, session overrides, MCP servers and allowlists, skills, secret metadata and
/// references, the toolhost singleton, foreign keys/cascades and the v4→v5→v6→v7 migrations.

///|
fn[T] unwrap_err(result : Result[T, String], what : String) -> String raise {
  match result {
    Ok(_) => fail(what + ": expected an error")
    Err(error) => error
  }
}

///|
fn seed_secret(
  home : String,
  id : String,
  kind : String,
  label : String,
) -> Unit raise {
  let row : SecretRow = {
    id,
    kind,
    label,
    fingerprint: "fp-" + id,
    created_at: 10L,
    updated_at: 10L,
  }
  match upsert_secret(home, row) {
    Ok(_) => ()
    Err(error) => fail("seed secret: " + error)
  }
}

///|
fn provider_row(
  name : String,
  base_url : String,
  credential_ref : String?,
  is_default : Bool,
  enabled : Bool,
  ts : Int64,
) -> ProviderRow {
  {
    name,
    base_url,
    style: "openai",
    api_tags_json: "[]",
    anthropic_version: None,
    credential_ref,
    is_default,
    enabled,
    created_at: ts,
    updated_at: ts,
  }
}

///|
fn mcp_row(
  name : String,
  url : String,
  credential_ref : String?,
  enabled : Bool,
  ts : Int64,
) -> McpServerRow {
  {
    name,
    url,
    auth_header: "authorization",
    credential_ref,
    tools_json: "[]",
    artifact_json: None,
    enabled,
    created_at: ts,
    updated_at: ts,
  }
}

///|
fn skill_row(name : String, commit : String, ts : Int64) -> SkillRow {
  {
    name,
    description: "skill " + name,
    source: "git",
    source_url: "https://example.com/skills.git",
    source_ref: None,
    commit,
    manifest_sha256: "manifest-" + name,
    enabled: true,
    created_at: ts,
    updated_at: ts,
  }
}

///|
test "registry: providers CRUD, single default, session overrides, delete reassignment and FK" {
  let home = make_home("registry-providers")
  defer remove_tree(home)
  seed_secret(home, "sec_000000000000000000000001", "provider", "one")
  let one = match
    upsert_provider(
      home,
      provider_row(
        "one",
        "https://one.example/v1",
        Some("sec_000000000000000000000001"),
        true,
        true,
        10L,
      ),
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(one.is_default, true)
  assert_eq(one.created_at, 10L)
  let two = match
    upsert_provider(
      home,
      provider_row("two", "https://two.example/v1", None, false, true, 20L),
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(two.is_default, false)
  let listed = match list_providers(home) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 2)
  assert_eq(listed[0].name, "one")
  assert_eq(listed[1].name, "two")
  // Only one row can be the default: a second default clears the first.
  match upsert_provider(home, { ..two, is_default: true, updated_at: 21L, }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    expect_some(unwrap_ok(get_provider(home, "one"), "get one"), "one").is_default,
    false,
  )
  assert_eq(
    expect_some(unwrap_ok(get_provider(home, "two"), "get two"), "two").is_default,
    true,
  )
  // set_default_provider moves the flag and reports a missing/disabled provider.
  match set_default_provider(home, "one", 30L) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    expect_some(unwrap_ok(get_provider(home, "one"), "get one"), "one").is_default,
    true,
  )
  assert_eq(
    expect_some(unwrap_ok(get_provider(home, "two"), "get two"), "two").is_default,
    false,
  )
  check(
    unwrap_err(set_default_provider(home, "missing", 30L), "set missing").contains(
      "does not exist",
    ),
    "set_default missing should name the provider",
  )
  // Updating an existing row keeps created_at.
  let updated = match
    upsert_provider(home, {
      ..provider_row(
        "one",
        "https://one.example/v2",
        Some("sec_000000000000000000000001"),
        true,
        true,
        99L,
      ),
      style: "anthropic",
      api_tags_json: "[\"a\",\"b\"]",
      anthropic_version: Some("2023-06-01"),
    }) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(updated.created_at, 10L)
  assert_eq(updated.updated_at, 99L)
  assert_eq(updated.base_url, "https://one.example/v2")
  assert_eq(updated.style, "anthropic")
  // Session overrides.
  match set_session_provider(home, "s1", Some("two")) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match set_session_provider(home, "s2", Some("one")) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    unwrap_ok(get_session_provider(home, "s1"), "s1 override"),
    Some("two"),
  )
  assert_eq(unwrap_ok(get_session_provider(home, "s9"), "s9 override"), None)
  let sessions = unwrap_ok(list_provider_sessions(home), "session overrides")
  assert_eq(sessions.length(), 2)
  assert_eq(sessions[0].0, "s1")
  assert_eq(sessions[0].1, "two")
  check(
    unwrap_err(
      set_session_provider(home, "s1", Some("missing")),
      "override missing",
    ).contains("does not exist"),
    "an override to a missing provider should be refused before the FK",
  )
  // Deleting the default provider reassigns the default to the first remaining enabled one
  // and cascades its session overrides away.
  let removed = unwrap_ok(delete_provider(home, "one", 100L), "delete one")
  assert_eq(removed, true)
  assert_eq(
    unwrap_ok(get_session_provider(home, "s2"), "s2 after delete"),
    None,
  )
  let two_after = expect_some(
    unwrap_ok(get_provider(home, "two"), "two after delete"),
    "two",
  )
  assert_eq(two_after.is_default, true)
  assert_eq(
    unwrap_ok(delete_provider(home, "one", 100L), "delete again"),
    false,
  )
  // Disabling the default clears it; no enabled provider means no default. Setting a
  // disabled provider as default is refused.
  match
    upsert_provider(home, {
      ..two_after,
      enabled: false,
      is_default: false,
      updated_at: 110L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(unwrap_ok(ensure_default_provider(home, 111L), "ensure none"), None)
  check(
    unwrap_err(set_default_provider(home, "two", 112L), "default disabled").contains(
      "is disabled",
    ),
    "a disabled provider cannot be the default",
  )
  // FK: credential_ref must name an existing secret row.
  let missing_fk = upsert_provider(
    home,
    provider_row(
      "bad",
      "https://bad.example/v1",
      Some("sec_000000000000000000000009"),
      false,
      true,
      120L,
    ),
  )
  check(
    unwrap_err(missing_fk, "bogus credential_ref").contains("FOREIGN KEY"),
    "an unknown credential_ref must fail the FK",
  )
}

///|
test "registry: secret metadata, references and FK-restricted delete" {
  let home = make_home("registry-secrets")
  defer remove_tree(home)
  seed_secret(home, "sec_000000000000000000000001", "provider", "provider one")
  seed_secret(home, "sec_000000000000000000000002", "mcp", "mcp one")
  let secrets = unwrap_ok(list_secrets(home), "list secrets")
  assert_eq(secrets.length(), 2)
  assert_eq(secrets[0].id, "sec_000000000000000000000001")
  assert_eq(secrets[0].kind, "provider")
  assert_eq(secrets[0].label, "provider one")
  assert_eq(secrets[0].fingerprint, "fp-sec_000000000000000000000001")
  match
    upsert_provider(
      home,
      provider_row(
        "one",
        "https://one.example/v1",
        Some("sec_000000000000000000000001"),
        false,
        true,
        10L,
      ),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match
    upsert_mcp_server(
      home,
      mcp_row(
        "tools",
        "https://mcp.example/tools",
        Some("sec_000000000000000000000001"),
        true,
        10L,
      ),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let refs = unwrap_ok(
    secret_references(home, "sec_000000000000000000000001"),
    "refs",
  )
  assert_eq(refs.length(), 2)
  assert_eq(refs[0], "provider:one")
  assert_eq(refs[1], "mcp_server:tools")
  check(
    unwrap_err(
      delete_secret(home, "sec_000000000000000000000001"),
      "delete referenced",
    ).contains("still referenced"),
    "a referenced secret must refuse deletion",
  )
  // Unreference: first the provider, then the MCP server; only then does delete succeed.
  match
    upsert_provider(
      home,
      provider_row("one", "https://one.example/v1", None, false, true, 20L),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  check(
    unwrap_err(delete_secret(home, "sec_000000000000000000000001"), "still mcp").contains(
      "mcp_server:tools",
    ),
    "the remaining MCP reference should be named",
  )
  match
    upsert_mcp_server(
      home,
      mcp_row("tools", "https://mcp.example/tools", None, true, 21L),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    unwrap_ok(
      delete_secret(home, "sec_000000000000000000000001"),
      "delete unreferenced",
    ),
    true,
  )
  expect_none(
    unwrap_ok(get_secret(home, "sec_000000000000000000000001"), "get deleted"),
    "deleted secret",
  )
  assert_eq(
    unwrap_ok(
      delete_secret(home, "sec_000000000000000000000001"),
      "delete again",
    ),
    false,
  )
  assert_eq(
    unwrap_ok(
      secret_references(home, "sec_000000000000000000000002"),
      "unused refs",
    ).length(),
    0,
  )
}

///|
test "registry: MCP servers, per-server allowlists and cascade delete" {
  let home = make_home("registry-mcp")
  defer remove_tree(home)
  match
    upsert_mcp_server(
      home,
      mcp_row("alpha", "https://mcp.example/alpha", None, true, 10L),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match
    upsert_mcp_server(
      home,
      mcp_row("beta", "https://mcp.example/beta", None, true, 20L),
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // Allowlist rows are sorted and deduplicated; an empty array clears them (all sessions).
  match set_mcp_server_allowlist(home, "alpha", Some(["s2", "s1", "s1"])) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    unwrap_ok(list_mcp_server_allowlist(home, "alpha"), "alpha allowlist").join(
      ",",
    ),
    "s1,s2",
  )
  assert_eq(
    unwrap_ok(list_mcp_server_allowlist(home, "beta"), "beta allowlist").length(),
    0,
  )
  let pairs = unwrap_ok(list_mcp_server_sessions(home), "all allowlists")
  assert_eq(pairs.length(), 2)
  assert_eq(pairs[0].0, "alpha")
  assert_eq(pairs[0].1, "s1")
  assert_eq(pairs[1].1, "s2")
  match set_mcp_server_allowlist(home, "alpha", Some([])) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(
    unwrap_ok(list_mcp_server_allowlist(home, "alpha"), "cleared allowlist").length(),
    0,
  )
  check(
    unwrap_err(
      set_mcp_server_allowlist(home, "missing", Some(["s1"])),
      "allowlist missing",
    ).contains("does not exist"),
    "an allowlist for a missing server should name it",
  )
  // Updating keeps created_at.
  let updated = match
    upsert_mcp_server(home, {
      ..mcp_row("alpha", "https://mcp.example/alpha2", None, false, 30L),
      tools_json: "[{\"name\":\"t\",\"description\":\"\",\"inputSchema\":{}}]",
      artifact_json: Some("{}"),
    }) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(updated.created_at, 10L)
  assert_eq(updated.updated_at, 30L)
  assert_eq(updated.url, "https://mcp.example/alpha2")
  assert_eq(updated.enabled, false)
  // Deleting a server cascades its allowlist rows.
  match set_mcp_server_allowlist(home, "beta", Some(["s3"])) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(unwrap_ok(delete_mcp_server(home, "beta"), "delete beta"), true)
  expect_none(unwrap_ok(get_mcp_server(home, "beta"), "get beta"), "beta")
  assert_eq(
    unwrap_ok(list_mcp_server_sessions(home), "pairs after delete").length(),
    0,
  )
  assert_eq(
    unwrap_ok(delete_mcp_server(home, "beta"), "delete beta again"),
    false,
  )
  // FK: credential_ref must name an existing secret.
  let bad = upsert_mcp_server(
    home,
    mcp_row(
      "bad",
      "https://mcp.example/bad",
      Some("sec_000000000000000000000009"),
      true,
      40L,
    ),
  )
  check(
    unwrap_err(bad, "bogus mcp credential_ref").contains("FOREIGN KEY"),
    "an unknown MCP credential_ref must fail the FK",
  )
}

///|
test "registry: skills upsert replaces the same name and preserves created_at" {
  let home = make_home("registry-skills")
  defer remove_tree(home)
  let commit_a = "a".repeat(40)
  let commit_b = "b".repeat(40)
  match upsert_skill(home, skill_row("alpha", commit_a, 10L)) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let listed = unwrap_ok(list_skills(home), "list skills")
  assert_eq(listed.length(), 1)
  assert_eq(listed[0].name, "alpha")
  assert_eq(listed[0].source, "git")
  assert_eq(listed[0].source_ref, None)
  assert_eq(listed[0].commit, commit_a)
  let replaced = match
    upsert_skill(home, {
      ..skill_row("alpha", commit_b, 50L),
      description: "replaced",
      source_ref: Some("main"),
      updated_at: 50L,
    }) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(replaced.created_at, 10L)
  assert_eq(replaced.updated_at, 50L)
  assert_eq(replaced.description, "replaced")
  assert_eq(replaced.source_ref, Some("main"))
  assert_eq(replaced.commit, commit_b)
  match upsert_skill(home, skill_row("beta", commit_a, 60L)) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  assert_eq(unwrap_ok(list_skills(home), "list two").length(), 2)
  // Only git is a valid source.
  check(
    unwrap_err(
      upsert_skill(home, { ..skill_row("bad", commit_a, 70L), source: "local", }),
      "bad source",
    ).contains("must be \"git\""),
    "a non-git skill source should be refused",
  )
  assert_eq(unwrap_ok(delete_skill(home, "alpha"), "delete alpha"), true)
  expect_none(unwrap_ok(get_skill(home, "alpha"), "get alpha"), "alpha")
  assert_eq(unwrap_ok(delete_skill(home, "alpha"), "delete alpha again"), false)
  assert_eq(unwrap_ok(list_skills(home), "list after delete").length(), 1)
}

///|
test "registry: toolhost is a singleton row with a managed|external mode" {
  let home = make_home("registry-toolhost")
  defer remove_tree(home)
  expect_none(unwrap_ok(get_toolhost(home), "empty toolhost"), "toolhost")
  let managed : ToolhostRow = {
    mode: "managed",
    url: "http://limes-toolhost:19876",
    image: "limes-toolhost:dev",
    status: "running",
    detail: "",
    updated_at: 10L,
  }
  let saved = match save_toolhost(home, managed) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(saved.mode, "managed")
  assert_eq(saved.status, "running")
  let external : ToolhostRow = {
    mode: "external",
    url: "http://127.0.0.1:9999",
    image: "limes-toolhost:dev",
    status: "external",
    detail: "override",
    updated_at: 20L,
  }
  match save_toolhost(home, external) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let db = open_ok(home)
  let rows = raw_text(db.handle, "SELECT id FROM toolhost")
  db.close()
  assert_eq(rows.length(), 1)
  let stored = unwrap_ok(get_toolhost(home), "stored toolhost")
  match stored {
    Some(row) => {
      assert_eq(row.mode, "external")
      assert_eq(row.url, "http://127.0.0.1:9999")
      assert_eq(row.updated_at, 20L)
    }
    None => fail("toolhost row missing after save")
  }
  check(
    unwrap_err(
      save_toolhost(home, { ..managed, mode: "other", }),
      "bad toolhost mode",
    ).contains("mode must be"),
    "an unknown toolhost mode should be refused",
  )
}

///|
test "registry: a v4 database migrates to v7 with rows preserved, registry tables empty and audit detail added" {
  let home = make_home("registry-migration-v4-v5")
  defer remove_tree(home)
  let path = control_db_path(home)
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, schema_v3_sql)
  raw_exec_ok(raw, schema_v4_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 4")
  raw_exec_ok(
    raw,
    "INSERT INTO launches(ts, session, request_id, record_json) VALUES (10, 's1', 'req-1', '" +
    launch_line +
    "')",
  )
  raw_exec_ok(
    raw, "INSERT INTO console_audit(ts, user, action, session, ok) VALUES (11, 'person', 'launch', 's1', 1)",
  )
  raw_exec_ok(
    raw, "INSERT INTO projects(id, name, repo_url, ref, instructions, created_at, updated_at) VALUES ('prj_a', 'Proj', 'https://example.com/p.git', 'main', 'do it', 50, 60)",
  )
  // Pre-migration: v5-v7 tables do not exist and the version is 4.
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 4L)
  check(
    raw_exec_error(raw, "SELECT * FROM providers LIMIT 1").contains(
      "no such table",
    ),
    "v4 should not have a providers table",
  )
  raw_close(raw)
  // Opening migrates v4→v5→v6→v7 in place: existing rows survive, all seven registry
  // tables are created empty (no import from removed operator files), console_audit gains
  // the schema-v6 detail default and the schema-v7 outbox starts empty.
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], launch_line)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 1)
  assert_eq(audits[0].user, "person")
  assert_eq(audits[0].detail, "")
  let project = match db.get_project("prj_a") {
    Ok(Some(value)) => value
    Ok(None) => fail("project row lost in v4→v5→v6→v7 migration")
    Err(error) => fail(error)
  }
  assert_eq(project.name, "Proj")
  for
    table in [
      "providers", "provider_sessions", "mcp_servers", "mcp_server_sessions", "skills",
      "secrets", "toolhost", "outbox",
    ] {
    check(
      raw_int_one(db.handle, "SELECT COUNT(*) FROM " + table) == 0L,
      "registry table " + table + " should start empty",
    )
  }
  db.close()
  // Reopening is a no-op at v7.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  assert_eq(
    unwrap_ok(list_providers(home), "providers after reopen").length(),
    0,
  )
}
