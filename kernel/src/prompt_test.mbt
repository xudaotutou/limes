// Black-box tests for the model-facing prompt: the contract lines a model is given, the
// status footer it is promised, and the way sub-agents appear only when this run can offer
// them. Copy is part of the protocol, so it is asserted, not just checked for non-emptiness.

///|
test "prompt: the JSON-only reply contract is stated" {
  let p = @protocol.system_prompt(false, [])
  assert_true(
    p.contains("Reply with exactly one JSON object and nothing else."),
  )
}

///|
test "prompt: the exec shapes and stop fields are documented" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("{\"action\":\"exec\",\"shell\":\"<a bash command>\""))
  assert_true(
    p.contains("{\"action\":\"exec\",\"commands\":[{\"shell\":\"<cmd>\""),
  )
  assert_true(p.contains("\"stop_on\":[\"<text>\", ...]"))
  assert_true(p.contains("\"stop_on\":\"<text>\""))
  assert_true(p.contains("\"hang_s\":<1-86400>"))
  assert_true(p.contains("\"stream\":true"))
  assert_true(p.contains("up to 16 patterns"))
  assert_true(p.contains("each up to 256 characters"))
  assert_true(p.contains("if it produces no output for that long"))
  assert_true(p.contains("exit code 124"))
}

///|
test "prompt: streaming is honest about when the model sees output" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("reads its output chunks as they arrive"))
  assert_true(
    p.contains("stops the command as soon as a stop_on pattern matches"),
  )
  assert_true(
    p.contains(
      "You still receive the result as one observation at the end of the turn; you do not see output while the command is running.",
    ),
  )
  assert_true(!p.contains("live output"))
  assert_true(!p.contains("see output as it arrives"))
}

///|
test "prompt: the task shapes are documented" {
  let p = @protocol.system_prompt(false, [])
  assert_true(
    p.contains("{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\""),
  )
  assert_true(
    p.contains("{\"action\":\"task\",\"op\":\"poll\"|\"wait\"|\"cancel\""),
  )
  assert_true(p.contains("{\"action\":\"task\",\"op\":\"all\"}"))
}

///|
test "prompt: the done shape is documented" {
  let p = @protocol.system_prompt(false, [])
  assert_true(
    p.contains(
      "{\"action\":\"done\",\"summary\":\"<what was produced and where>\"}",
    ),
  )
}

///|
test "prompt: the status footer example is promised verbatim" {
  let p = @protocol.system_prompt(false, [])
  assert_true(
    p.contains(
      "[turn 4 | 9 msgs | ctx 18.4k/128.0k | 22.1k in / 640 out | $0.0031 | 4m12s]",
    ),
  )
  assert_true(p.contains("Every observation ends with one status line"))
}

///|
test "prompt: the transcript contract is stated" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("$LIMES_TRANSCRIPT"))
  assert_true(p.contains("$LIMES_SESSION_DIR"))
  assert_true(p.contains("It is an array of {\"role\",\"content\"} messages"))
  assert_true(p.contains("nothing overwrites them"))
}

///|
test "prompt: the skills and external-tools lines are stated" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("$LIMES_SESSION_DIR/skills/index.json"))
  assert_true(p.contains("SKILL.md"))
  assert_true(p.contains("limes-mcp list"))
  assert_true(p.contains("$LIMES_MCP_CATALOG"))
}

///|
test "prompt: human messages are explained" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("\"[human] ...\""))
  assert_true(p.contains("exit code 130"))
}

///|
test "prompt: it ends on the work-until-done instruction" {
  let p = @protocol.system_prompt(false, [])
  assert_true(
    p.has_suffix(
      "Work until the task is done, then reply with done and a short summary.",
    ),
  )
  assert_true(p.length() >= 3000)
  assert_true(p.length() <= 6000)
  assert_eq(@protocol.system_prompt(false, []), p)
}

///|
test "prompt: without subagents there is no agent task at all" {
  let p = @protocol.system_prompt(false, [])
  assert_true(!p.contains("kind\":\"agent\""))
  assert_true(!p.contains("harness"))
}

///|
test "prompt: subagents with harnesses list every offered loop" {
  let p = @protocol.system_prompt(true, [
    ("plan", "re-state the plan"),
    ("minimal", "just do it"),
  ])
  assert_true(
    p.contains("{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"agent\""),
  )
  assert_true(p.contains("  - plan: re-state the plan"))
  assert_true(p.contains("  - minimal: just do it"))
  assert_true(p.contains("Every agent task must name its harness"))
}

///|
test "prompt: subagents without harnesses offer no agent task" {
  let with_none = @protocol.system_prompt(true, [])
  assert_true(!with_none.contains("kind\":\"agent\""))
  assert_eq(with_none, @protocol.system_prompt(false, []))
}

///|
test "prompt: harness names never appear when subagents are off" {
  let p = @protocol.system_prompt(false, [("plan", "re-state the plan")])
  assert_true(!p.contains("plan"))
  assert_true(!p.contains("\"harness\""))
}

///|
test "prompt: bash basics are stated honestly" {
  let p = @protocol.system_prompt(false, [])
  assert_true(p.contains("Each exec is a fresh shell"))
  assert_true(p.contains("cd and environment exports do not persist"))
  assert_true(p.contains("stdin is closed (/dev/null)"))
  assert_true(p.contains("timeout_s defaults to 120"))
  assert_true(p.contains("[output truncated at N bytes]"))
  assert_true(p.contains("$LIMES_SESSION_DIR/log/tasks/1.out"))
  assert_true(p.contains("A local shell task's \"workdir\""))
  assert_true(p.contains("\"background\":true is shorthand"))
  assert_true(
    p.contains(
      "stop_on, hang_s and stream apply only to a single foreground exec",
    ),
  )
  assert_true(p.contains("must stay inside the task working directory"))
  assert_true(p.contains("$LIMES_WORKDIR on the local runtime"))
  assert_true(p.contains("exec and batch take no workdir/env"))
  assert_true(p.contains("a remote shell task takes an absolute sandbox path"))
  assert_true(p.contains("A local shell task timing out ends cancelled"))
  assert_true(p.contains("its log ends with [killed after Ns timeout]"))
  assert_true(p.contains("A batch runs together"))
  assert_true(p.contains("it is all foreground or all background"))
  // Freehand: the prompt states capabilities, limits and facts; it does not script the
  // model's next move.
  assert_true(!p.contains("send two replies"))
  assert_true(!p.contains("combine them in one line"))
  assert_true(!p.contains("set timeout_s to the time it deserves"))
}
