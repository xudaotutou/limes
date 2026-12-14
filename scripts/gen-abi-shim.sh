#!/bin/sh
# wit-bindgen owns kernel/gen and the kernel/gen-agent* trees; the one hand-written thing in
# each is the import that lets the generated ABI delegate to hand-written MoonBit. The agent
# and harness shims also need the async runtime types (their export is an `async func`).
# Keeping this here makes `make bindings` reproducible: regenerate, then re-apply this shim.
set -eu

write() { # path, body
  pkg=$1
  [ -f "$pkg" ] || { echo "generated package missing: $pkg (run make bindings)" >&2; exit 1; }
  cat > "$pkg"
}

create() { # path, body: a file wit-bindgen does not write, kept reproducible by rewriting it
  cat > "$1"
}

write kernel/gen/interface/limes/kernel/api/moon.pkg <<'PKG'
import {
  "limes/kernel/src" @protocol,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen/interface/limes/kernel/api/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the agent logic lives in limes/kernel/src
/// so it stays an ordinary, unit-testable MoonBit library.

///|
pub fn step(turn : UInt, ctx_tokens : UInt, ctx_limit : UInt, reply : String) -> String {
  @protocol.step(turn.reinterpret_as_int(), ctx_tokens.reinterpret_as_int(),
    ctx_limit.reinterpret_as_int(), reply)
}

///|
pub fn prompt() -> String {
  // The fixture always describes the full surface: it exists to exercise the protocol.
  @protocol.system_prompt(true, [])
}

///|
pub fn version() -> String {
  @protocol.version_line()
}
MBT

write kernel/gen-agent/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/agent" @agent_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/agent
/// so it stays ordinary, testable MoonBit.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @agent_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @agent_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @agent_impl.version_line()
}
MBT

# The second harness is the same world, so it gets its own generated tree and its own shim:
# the ABI is identical, only the package the exports delegate to differs.
write kernel/gen-agent-plan/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/harnesses/plan" @plan_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent-plan/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/plan adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @plan_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @plan_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @plan_impl.version_line()
}
MBT

# The third harness (CodeAct) is the same world again: another generated tree, another shim,
# with only the entry package below the ABI different.
write kernel/gen-agent-code/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/harnesses/code" @code_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent-code/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/code adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @code_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @code_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @code_impl.version_line()
}
MBT

# The `verify` harness (critic) is the same world again: another generated tree, another shim,
# with only the entry package below the ABI different.
write kernel/gen-agent-verify/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/harnesses/verify" @verify_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent-verify/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/verify adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @verify_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @verify_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @verify_impl.version_line()
}
MBT

# The `research` harness is the same world again: another generated tree, another shim, with
# only the entry package below the ABI different.
write kernel/gen-agent-research/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/harnesses/research" @research_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent-research/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/research adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @research_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @research_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @research_impl.version_line()
}
MBT

# The `code-moonbit` harness is the same world again, for this repository's own MoonBit.
write kernel/gen-agent-code-moonbit/interface/limes/agent/agent/moon.pkg <<'PKG'
import {
  "limes/kernel/harnesses/code-moonbit" @code_moonbit_impl,
  "limes/kernel/async-core" @async-core,
}

// The generated FFI uses inline wasm helpers the wasm backend warns about by design.
warnings = "-44-unused_async"
PKG

create kernel/gen-agent-code-moonbit/interface/limes/agent/agent/impl.mbt <<'MBT'
/// The generated package holds the component ABI; the loop lives in limes/kernel/loop and
/// this harness is the policy limes/kernel/harnesses/code-moonbit adds to it.

///|
pub async fn run(
  task : String,
  background_group : @async-core.TaskGroup[Unit],
) -> Result[String, String] {
  @code_moonbit_impl.run(task, background_group)
}

///|
pub async fn prompt(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @code_moonbit_impl.system_prompt()
}

///|
pub async fn version(_background_group : @async-core.TaskGroup[Unit]) -> String {
  @code_moonbit_impl.version_line()
}
MBT
