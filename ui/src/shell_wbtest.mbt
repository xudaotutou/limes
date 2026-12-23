///|
/// White-box tests for the pure helpers the fine-grained shell uses to key its reactive lists
/// and format its detail metadata. DOM construction and the live updates stay covered by
/// `ui/test/wire.test.mjs`.

///|
test "session_ids and session_with_id: keyed list order and safe fallback" {
  let sessions = parse_sessions(
    "[{\"session\":\"s1\",\"task\":\"first\"},{\"session\":\"s2\",\"task\":\"second\",\"status\":\"done\",\"turns\":4}]",
  )
  assert_eq(session_ids(sessions).join(","), "s1,s2")
  assert_eq(session_with_id(sessions, "s2").task, "second")
  assert_eq(session_with_id(sessions, "s2").status, "done")
  assert_eq(session_with_id(sessions, "s2").turns, 4)
  // A missing row keeps the requested id but carries no stale data from another row.
  let missing = session_with_id(sessions, "gone")
  assert_eq(missing.id, "gone")
  assert_eq(missing.status, "")
  assert_eq(missing.task, "")
  assert_eq(missing.turns, 0)
  assert_eq(missing.cost_usd, 0.0)
}

///|
test "timeline_seq_keys and timeline_event_with_seq: ordered keys and current event" {
  let events = parse_events(
    "[{\"seq\":0,\"kind\":\"system\",\"detail\":\"hello\"},{\"seq\":1,\"kind\":\"tool\",\"detail\":\"run\"}]",
  )
  assert_eq(timeline_seq_keys(events).length(), 2)
  assert_eq(timeline_seq_keys(events)[0], 0)
  assert_eq(timeline_seq_keys(events)[1], 1)
  assert_eq(timeline_event_with_seq(events, 1).detail, "run")
  assert_eq(timeline_event_with_seq(events, 1).kind, "tool")
  // A row whose event is leaving the list renders as an empty unknown event rather than a
  // stale earlier row.
  let missing = timeline_event_with_seq(events, 9)
  assert_eq(missing.seq, 9)
  assert_eq(missing.kind, "")
  assert_eq(missing.detail, "")
}

///|
test "meta facts and subtask lines: running/status, spend, loop and delegated tasks" {
  let meta = parse_detail(
    "{\"running\":true,\"status\":\"running\",\"turns\":2,\"cost_usd\":0.5,\"summary\":\"done\",\"harness\":\"minimal\",\"subtasks\":[{\"kind\":\"agent\",\"harness\":\"plan\",\"state\":\"done\"},{\"kind\":\"shell\",\"harness\":\"\",\"state\":\"ok\"}]}",
  )
  match meta {
    Some(loaded) => {
      assert_eq(
        meta_facts_text(loaded),
        "running · 2 turns · $0.50 · loop minimal",
      )
      assert_eq(loaded.subtasks.length(), 2)
      assert_eq(subtask_text(loaded.subtasks[0]), "agent · plan · done")
      assert_eq(subtask_text(loaded.subtasks[1]), "shell · ok")
    }
    None => assert_true(false)
  }
  // A settled session shows its status word instead of "running".
  let settled = parse_detail(
    "{\"running\":false,\"status\":\"done\",\"turns\":7,\"cost_usd\":0.0}",
  )
  match settled {
    Some(loaded) =>
      assert_eq(meta_facts_text(loaded), "done · 7 turns · $0.00")
    None => assert_true(false)
  }
}

///|
test "action_hints_text: no loaded meta, all available, and the unavailable reasons" {
  assert_eq(action_hints_text(None), "")
  let available = parse_detail(
    "{\"running\":true,\"status\":\"running\",\"capabilities\":{\"send_message\":true,\"stop_command\":true,\"stop_session\":true}}",
  )
  assert_eq(action_hints_text(available), "")
  let blocked = parse_detail(
    "{\"running\":true,\"status\":\"running\",\"capabilities\":{\"send_message\":false,\"stop_command\":false,\"stop_session\":true}}",
  )
  let hints = action_hints_text(blocked)
  assert_true(
    hints.contains("Sending messages is unavailable for this session."),
  )
  assert_true(
    hints.contains(
      "Stopping the running command is unavailable for this session.",
    ),
  )
  // A gate that does not hold contributes no empty separator.
  assert_eq(
    action_hints_text(blocked) ==
    "Sending messages is unavailable for this session. Stopping the running command is unavailable for this session.",
    true,
  )
}

///|
test "project_for_id and project_option_text: select lookup and labels" {
  let projects : Array[ProjectInfo] = [
    {
      id: "p1",
      name: "Alpha",
      repo_url: "https://example.com/o/a.git",
      git_ref: "",
      instructions: "",
      created_at: "",
      updated_at: "",
    },
    {
      id: "p2",
      name: "",
      repo_url: "file:///tmp/b.git",
      git_ref: "",
      instructions: "",
      created_at: "",
      updated_at: "",
    },
    {
      id: "p3",
      name: "Gamma",
      repo_url: "",
      git_ref: "",
      instructions: "",
      created_at: "",
      updated_at: "",
    },
  ]
  match project_for_id(projects, "p1") {
    Some(project) =>
      assert_eq(
        project_option_text(project),
        "Alpha — https://example.com/o/a.git",
      )
    None => assert_true(false)
  }
  match project_for_id(projects, "p2") {
    Some(project) =>
      assert_eq(project_option_text(project), "file:///tmp/b.git")
    None => assert_true(false)
  }
  match project_for_id(projects, "p3") {
    Some(project) => assert_eq(project_option_text(project), "Gamma")
    None => assert_true(false)
  }
  assert_eq(project_for_id(projects, "gone") is None, true)
}
