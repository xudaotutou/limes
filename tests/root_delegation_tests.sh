#!/bin/sh
# Whole-task root delegation, at the prompt boundary.
#
# A run that offers a loop other than the one it is running may hand the ENTIRE task to that
# loop: spawn an agent task naming it with the whole task as the spec, wait, and return the
# child's summary. This suite pins that capability notice and the behaviours around it, not
# the wording of an implementation:
#
#   a  a minimal root with the plan loop offered delegates the whole task and returns the
#      child's summary (the child really runs the plan component)
#   b  no-delegation regression: the notice is a capability, so a run that fits does the task
#      itself and starts no sub-agent
#   c  subagents=false: the notice is absent and an agent spawn is refused as before
#   d  only one loop offered: there is nowhere to delegate, so the notice is absent
#   e  a failed child is reported as a failure, not as a made-up done summary
#
# Offline: LIMES_MOCK scripts every model turn, no key and no network. Binaries come from the
# normal build (`make host`, `make kernel`); when one is absent the suite skips, it never builds.
#
# Run from the repository root: sh tests/root_delegation_tests.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
MINIMAL=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
PLAN=${LIMES_PLAN_COMPONENT:-$ROOT/build/components/limes-harness-plan.component.wasm}
TMP=$(mktemp -d)
trap 'remove_tmp "$TMP"' EXIT
fails=0
checks=0

ok()  { checks=$((checks + 1)); printf 'ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi
}

if [ ! -x "$LIMES_BIN" ]; then
  printf 'skip root_delegation: %s is missing (run make host)\n' "$LIMES_BIN"
  exit 0
fi
if [ ! -f "$MINIMAL" ]; then
  printf 'skip root_delegation: agent component missing: %s (run make kernel)\n' "$MINIMAL"
  exit 0
fi
if [ ! -f "$PLAN" ]; then
  printf 'skip root_delegation: plan component missing: %s (run make kernel)\n' "$PLAN"
  exit 0
fi

# A hung session must fail the suite, not hang `make check`.
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT="timeout 180"
else
  TIMEOUT=""
fi

# The marker the prompt prints when a different loop is a delegation target.
NOTICE='Delegation is a capability, not a rule'
SHAPE='{"action":"task","op":"spawn","kind":"agent","harness":"<name>","spec":"<the whole task>"}'

# ---- a: the whole task is delegated to the plan loop and its summary returned ---------
# The root is the minimal component; the plan component is offered under its own name. The
# child's summary is the parent's answer, which is only possible if the runtime delivered it
# through the wait observation after the child's own loop finished.
work=$TMP/a
mkdir -p "$work"
cat > "$TMP/a.mock" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","harness":"plan","spec":"sort the numbers and report the count"}
{"action":"task","op":"wait","id":1,"timeout_s":60}
{"action":"done","summary":"child counted 42 numbers"}
@key=sort the numbers and report the count {"action":"done","summary":"child counted 42 numbers"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/a.mock" LIMES_HOME="$work/.limes" \
  LIMES_HARNESSES="plan=$PLAN" LIMES_AGENT_COMPONENT="$MINIMAL" $TIMEOUT \
  "$LIMES_BIN" run --allow-subagents --session delegate "delegate the whole task" \
  > "$TMP/a.out" 2> "$TMP/a.err")
a_rc=$?
set -e
check "a: the delegating run finishes" "0" "$a_rc"
check "a: the root returns the child's summary" "child counted 42 numbers" "$(cat "$TMP/a.out")"
a_session=$work/.limes/sessions/delegate
a_meta=$a_session/agents/agent-1/meta.json
check "a: the delegated child ran the plan loop" "plan" "$(jq -r .harness "$a_meta" 2>/dev/null || echo missing)"
check "a: the delegated child finished" "done" "$(jq -r .status "$a_meta" 2>/dev/null || echo missing)"
a_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$a_session/transcript.json" 2>/dev/null || true)
case $a_notes in
  *'task 1 finished: child counted 42 numbers'*)
    ok "a: the child's summary reached the parent's wait observation" ;;
  *) bad "a: no child summary in the parent's transcript" ;;
esac
check "a: the root itself ran the minimal loop" "minimal" \
  "$(jq -r .harness "$a_session/meta.json" 2>/dev/null || echo missing)"

# The prompt that made the delegation discoverable: both loops are listed and the handover
# shape is described, but the current loop is still allowed to do the task itself.
a_prompt=$(cd "$TMP" && LIMES_AGENT_COMPONENT="$MINIMAL" LIMES_HARNESSES="plan=$PLAN" \
  $TIMEOUT "$LIMES_BIN" prompt --allow-subagents 2> "$TMP/a.prompt.err")
case $a_prompt in
  *"$NOTICE"*) ok "a: the prompt advertises whole-task delegation" ;;
  *) bad "a: the prompt does not advertise whole-task delegation" ;;
esac
case $a_prompt in
  *"$SHAPE"*) ok "a: the prompt states the handover action shape" ;;
  *) bad "a: the prompt does not state the handover action shape" ;;
esac
case $a_prompt in
  *'Do not delegate to the loop you are currently running'*)
    ok "a: the prompt rules out self-recursion" ;;
  *) bad "a: the prompt does not rule out self-recursion" ;;
esac
case $a_prompt in
  *'  - plan: plans a short sequence first'*)
    ok "a: the offered loop is listed with its hint" ;;
  *) bad "a: the plan loop is not listed" ;;
esac

# ---- b: the notice is a capability, not a workflow rule -------------------------------
# A run that offers another loop may still do the work itself. The prompt has to say so, and
# the runtime must not spawn anything on the model's behalf.
work=$TMP/b
mkdir -p "$work"
cat > "$TMP/b.mock" <<'MOCK'
{"action":"exec","shell":"printf 'did it myself'","timeout_s":10}
{"action":"done","summary":"finished without delegating"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/b.mock" LIMES_HOME="$work/.limes" \
  LIMES_HARNESSES="plan=$PLAN" LIMES_AGENT_COMPONENT="$MINIMAL" $TIMEOUT \
  "$LIMES_BIN" run --allow-subagents --session self "do it yourself" \
  > "$TMP/b.out" 2> "$TMP/b.err")
b_rc=$?
set -e
check "b: the self-driven run finishes" "0" "$b_rc"
check "b: the root's own summary is returned" "finished without delegating" "$(cat "$TMP/b.out")"
if [ -e "$work/.limes/sessions/self/agents" ]; then
  bad "b: the runtime started a sub-agent the model did not ask for"
else
  ok "b: no sub-agent was started without a spawn reply"
fi
b_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/self/transcript.json" 2>/dev/null || true)
case $b_notes in
  *'did it myself'*) ok "b: the root's command ran in the root session" ;;
  *) bad "b: the root's command output is missing" ;;
esac
case "$a_prompt" in
  *'If the loop you are running fits the task, do it yourself.'*)
    ok "b: the prompt lets the current loop keep the task" ;;
  *) bad "b: the prompt does not let the current loop keep the task" ;;
esac

# ---- c: subagents=false keeps the old behaviour --------------------------------------
# No notice, no agent protocol line, and a spawn attempt is refused by the loop. The run
# then continues: the refusal is an observation, not a crash and not a fake child result.
c_prompt=$(cd "$TMP" && LIMES_AGENT_COMPONENT="$MINIMAL" LIMES_HARNESSES="plan=$PLAN" \
  $TIMEOUT "$LIMES_BIN" prompt 2> "$TMP/c.prompt.err")
case $c_prompt in
  *"$NOTICE"*) bad "c: the prompt advertises delegation while sub-agents are off" ;;
  *) ok "c: no delegation notice when sub-agents are off" ;;
esac
case $c_prompt in
  *'"harness"'*) bad "c: the prompt names a harness while sub-agents are off" ;;
  *) ok "c: no harness line when sub-agents are off" ;;
esac

work=$TMP/c
mkdir -p "$work"
cat > "$TMP/c.mock" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","harness":"plan","spec":"should not start"}
{"action":"done","summary":"continued after the refusal"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/c.mock" LIMES_HOME="$work/.limes" \
  LIMES_HARNESSES="plan=$PLAN" LIMES_AGENT_COMPONENT="$MINIMAL" $TIMEOUT \
  "$LIMES_BIN" run --session refused "try to delegate" \
  > "$TMP/c.out" 2> "$TMP/c.err")
c_rc=$?
set -e
check "c: the run continues after the refusal" "0" "$c_rc"
check "c: the root's own summary is returned" "continued after the refusal" "$(cat "$TMP/c.out")"
c_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$work/.limes/sessions/refused/transcript.json" 2>/dev/null || true)
case $c_notes in
  *'[harness] sub-agents are not available in this session'*)
    ok "c: the spawn attempt is refused with the existing message" ;;
  *) bad "c: the spawn attempt was not refused as before" ;;
esac
if [ -e "$work/.limes/sessions/refused/agents" ]; then
  bad "c: an agent task started even though sub-agents are off"
else
  ok "c: no agent session was created"
fi

# ---- d: one loop is only the current loop, so there is nothing to delegate to ---------
# The run's own component is always offered first. A list of one therefore names the loop
# that is asking; advertising a whole-task handover would invite self-recursion.
d_prompt=$(cd "$TMP" && LIMES_AGENT_COMPONENT="$MINIMAL" $TIMEOUT \
  "$LIMES_BIN" prompt --allow-subagents 2> "$TMP/d.prompt.err")
case $d_prompt in
  *"$NOTICE"*) bad "d: the prompt advertises delegation with only one loop" ;;
  *) ok "d: no delegation notice when the only loop is the current one" ;;
esac
case $d_prompt in
  *"$SHAPE"*) bad "d: the handover shape is printed with only one loop" ;;
  *) ok "d: no handover shape with only one loop" ;;
esac
case $d_prompt in
  *'  - minimal:'*) ok "d: the single offered loop is still listed" ;;
  *) bad "d: the single offered loop is not listed" ;;
esac
case $d_prompt in
  *'  - plan:'*) bad "d: a loop that was not loaded appears in the prompt" ;;
  *) ok "d: no unloaded loop appears in the prompt" ;;
esac

# ---- e: a failed child is a failure, never a fabricated summary ----------------------
# The child's own loop fails on a malformed exec reply. The parent's wait must report that
# failure, the child's record must say so, and the summary must not be invented from the
# child task spec.
work=$TMP/e
mkdir -p "$work"
cat > "$TMP/e.mock" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","harness":"plan","spec":"doomed child"}
{"action":"task","op":"wait","id":1,"timeout_s":60}
{"action":"done","summary":"child failed; reporting it rather than a result"}
@key=doomed child {"action":"exec"}
MOCK
set +e
(cd "$work" && LIMES_MOCK="$TMP/e.mock" LIMES_HOME="$work/.limes" \
  LIMES_HARNESSES="plan=$PLAN" LIMES_AGENT_COMPONENT="$MINIMAL" $TIMEOUT \
  "$LIMES_BIN" run --allow-subagents --session failed-child "delegate to a failing child" \
  > "$TMP/e.out" 2> "$TMP/e.err")
e_rc=$?
set -e
check "e: the parent run finishes" "0" "$e_rc"
check "e: the parent reports the failure, not a child result" \
  "child failed; reporting it rather than a result" "$(cat "$TMP/e.out")"
e_session=$work/.limes/sessions/failed-child
e_meta=$e_session/agents/agent-1/meta.json
check "e: the failed child's record says failed" "failed" \
  "$(jq -r .status "$e_meta" 2>/dev/null || echo missing)"
e_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$e_session/transcript.json" 2>/dev/null || true)
case $e_notes in
  *'task 1 failed:'*)
    ok "e: the parent's wait observation reports a failure" ;;
  *) bad "e: the parent's transcript does not report a failed task" ;;
esac
case $e_notes in
  *'task 1 finished:'*)
    bad "e: a failed child was reported as finished" ;;
  *) ok "e: a failed child is not reported as finished" ;;
esac
case $e_notes in
  *'doomed child'*)
    bad "e: the child task spec leaked into the parent's result" ;;
  *) ok "e: no fabricated child summary in the parent's result" ;;
esac

printf '\n%s\n' "----------------------------------------"
printf 'root delegation: %d checks, %d passed, %d failed\n' \
  "$checks" "$((checks - fails))" "$fails"
if [ "$fails" -eq 0 ]; then
  echo "all root delegation checks passed"
else
  echo "$fails root delegation check(s) failed"
  exit 1
fi
