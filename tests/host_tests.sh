#!/bin/sh
# Offline tests for the embedded runtime: the guest owns the loop, the Rust host serves
# its work / control / memory / llm / state imports. A scripted model keeps it key-free.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/tests/tmp.sh"
LIMES_BIN=${LIMES_BIN:-$ROOT/target/release/limes}
AGENT=${LIMES_AGENT_COMPONENT:-$ROOT/build/components/limes-agent.component.wasm}
PLAN=${LIMES_PLAN_COMPONENT:-$ROOT/build/components/limes-harness-plan.component.wasm}
KERNEL=${LIMES_KERNEL:-$ROOT/build/fixtures/limes-kernel.component.wasm}
TMP=$(mktemp -d)
trap 'remove_tmp "$TMP"' EXIT
fails=0

ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2] got [$3]"; fi; }

# State of any live process whose cwd is this command's work directory, or GONE.
#
# A command may run in its own user+PID namespace (`shell_prefix`, i.e. `unshare -U -p`):
# `$!` inside the command is then namespace-local, so reading host `/proc/$!` names an
# unrelated process — a kernel thread shows state I, and under hidepid nothing is readable
# at all. The grandchild inherits the command's cwd, which is the per-test work directory,
# so find it there instead of trusting the recorded pid.
grandchild_state() { # workdir
  want=$(cd "$1" 2>/dev/null && pwd -P) || { echo GONE; return; }
  found=""
  for p in /proc/[0-9]*; do
    [ "$(readlink "$p/cwd" 2>/dev/null || true)" = "$want" ] || continue
    st=$(awk -F') ' '{print substr($2,1,1)}' "$p/stat" 2>/dev/null || echo GONE)
    case $st in
      Z) ;;
      *) found="$st" ;;
    esac
  done
  echo "${found:-GONE}"
}

[ -x "$LIMES_BIN" ] || { echo "limes missing: $LIMES_BIN (run just host)" >&2; exit 1; }
[ -f "$AGENT" ] || { echo "agent component missing: $AGENT (run just kernel)" >&2; exit 1; }

# ---- the component's shape is the design --------------------------------------------
if command -v wasm-tools >/dev/null 2>&1; then
  wit=$(wasm-tools component wit "$AGENT")
  for iface in work control memory llm state; do
    case $wit in
      *"import limes:agent/$iface@0.3.0;"*) ok "the component imports $iface" ;;
      *) bad "the component does not import $iface" ;;
    esac
  done
  case $wit in
    *'export limes:agent/agent@0.3.0;'*) ok "the component exports the agent loop" ;;
    *) bad "the component does not export the agent loop" ;;
  esac
fi

# ---- the guest loop runs a task end to end ------------------------------------------
work=$TMP/work && mkdir -p "$work"
cat > "$TMP/mock.txt" <<'MOCK'
{"action":"exec","shell":"printf 'hello from the guest\n' > out.txt","timeout_s":10}
{"action":"exec","shell":"cat out.txt","timeout_s":5}
{"action":"done","summary":"wrote out.txt from the guest loop"}
MOCK
(cd "$work" && LIMES_MOCK="$TMP/mock.txt" LIMES_HOME="$work/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session s "write a greeting" > "$TMP/out" 2> "$TMP/err")
check "the guest loop reports its summary" "wrote out.txt from the guest loop" "$(cat "$TMP/out")"
check "the guest loop's command really ran" "hello from the guest" "$(cat "$work/out.txt")"
check "the transcript was persisted by memory.write" "6" "$(jq 'length' "$work/.limes/sessions/s/transcript.json")"
check "the transcript starts with the kernel's own prompt" "yes" \
  "$(jq -r '.[0].content | test("minimal cloud runtime") | if . then "yes" else "no" end' "$work/.limes/sessions/s/transcript.json")"
check "the command's output reached the model's context" "yes" \
  "$(jq -r '[.[] | select(.content | test("hello from the guest"))] | length > 0 | if . then "yes" else "no" end' "$work/.limes/sessions/s/transcript.json")"

# ---- a rejected step is fed back inside the guest loop ------------------------------
work2=$TMP/work2 && mkdir -p "$work2"
cat > "$TMP/mock2.txt" <<'MOCK'
I think I should look at the files first.
{"action":"exec","shell":"printf recovered > r.txt","timeout_s":5}
{"action":"done","summary":"recovered inside the guest"}
MOCK
(cd "$work2" && LIMES_MOCK="$TMP/mock2.txt" LIMES_HOME="$work2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session s "recover" > "$TMP/out2" 2> "$TMP/out2.err")
check "a prose reply is rejected and the loop continues" "recovered inside the guest" "$(cat "$TMP/out2")"
check "the rejection is in the transcript the guest keeps" "yes" \
  "$(jq -r '[.[] | select(.content | test("the step was rejected"))] | length > 0 | if . then "yes" else "no" end' "$work2/.limes/sessions/s/transcript.json")"

# ---- memory is the guest's: it can rewrite what the host stores --------------------
work3=$TMP/work3 && mkdir -p "$work3"
cat > "$TMP/mock3.txt" <<'MOCK'
{"action":"done","summary":"no history"}
MOCK
(cd "$work3" && LIMES_MOCK="$TMP/mock3.txt" LIMES_HOME="$work3/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session s "say nothing" > /dev/null 2>&1)
check "the guest's own transcript is what memory.read returns next time" "yes" \
  "$([ -f "$work3/.limes/sessions/s/transcript.json" ] && echo yes || echo no)"

# ---- exhaustion is an error, not a silent stop ------------------------------------
work4=$TMP/work4 && mkdir -p "$work4"
printf '{"action":"exec","shell":"true","timeout_s":1}\n' > "$TMP/mock4.txt"
i=0
while [ $i -lt 4 ]; do printf '{"action":"exec","shell":"true","timeout_s":1}\n' >> "$TMP/mock4.txt"; i=$((i + 1)); done
set +e
(cd "$work4" && LIMES_MOCK="$TMP/mock4.txt" LIMES_HOME="$work4/.limes" LIMES_MAX_TURNS=2 \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session s "never ends" > /dev/null 2> "$TMP/err4")
rc=$?
set -e
check "a turn-budget stop is a failure" "1" "$rc"
check "the failure names the budget" "yes" "$(grep -q 'stopped after 2 turns' "$TMP/err4" && echo yes || echo no)"

# ---- the meter: the guest sees real spend, and stops at the budget ------------------
# Prices are USD per 1M tokens, so micro-dollars are tokens x price: 1000 input at 0.15
# plus 200 output at 0.60 costs 270 micros a turn (the 100 cached tokens cost input rate).
work5=$TMP/work5 && mkdir -p "$work5"
cat > "$TMP/mock5.txt" <<'MOCK'
{"action":"exec","shell":"true","timeout_s":1}
{"action":"done","summary":"meter run finished"}
MOCK
(cd "$work5" && LIMES_MOCK="$TMP/mock5.txt" LIMES_MOCK_USAGE="1000,200,100" \
  LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_HOME="$work5/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session ok "meter, no ceiling" > "$TMP/meter-ok.out" 2> "$TMP/meter-ok.err")
check "a metered run still completes" "meter run finished" "$(cat "$TMP/meter-ok.out")"

set +e
(cd "$work5" && LIMES_MOCK="$TMP/mock5.txt" LIMES_MOCK_USAGE="1000,200,100" \
  LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_MAX_COST=0.0005 \
  LIMES_HOME="$work5/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session broke "meter, tiny ceiling" > /dev/null 2> "$TMP/meter-broke.err")
rc=$?
set -e
check "the guest stops when its spend reaches the budget" "1" "$rc"
check "the stop names the spend" "yes" \
  "$(grep -q 'spend reached the budget (540 micros)' "$TMP/meter-broke.err" && echo yes || echo no)"

# ---- one spend ceiling covers the tree, not one agent ------------------------------
# Every sub-agent used to get its own HostState and therefore its own counter, so a root
# that had spent half its ceiling could spawn children that each spent the whole ceiling
# again. The counter is shared through the tree now: the second agent to reach for the
# budget is refused.
#
# The root is pinned to two turns so it ends after spawn + wait. A parent that keeps making
# calls races the child for the same exhausted counter, and whichever side loses the race
# can cancel the other before its record is written; this test must not depend on that
# scheduling. The shared spend is still observable: whoever stops first names 630, and with
# two turns the root alone can account for at most 420 micros, so 630 includes the child.
worktreeparts=$TMP/worktreeparts && mkdir -p "$worktreeparts"
cat > "$TMP/mocktree.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","spec":"kid spends","harness":"minimal"}
{"action":"task","op":"wait","id":1,"timeout_s":30}
{"action":"done","summary":"tree finished"}
@key=kid spends {"action":"exec","shell":"true","timeout_s":5}
@key=kid spends {"action":"exec","shell":"true","timeout_s":5}
@key=kid spends {"action":"done","summary":"kid done"}
MOCK
set +e
(cd "$worktreeparts" && LIMES_MOCK="$TMP/mocktree.txt" LIMES_MOCK_USAGE="1000,100,0" \
  LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_MAX_COST=0.0006 LIMES_MAX_TURNS=2 \
  LIMES_HOME="$worktreeparts/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session tree "spawn a kid" \
  > /dev/null 2> "$TMP/tree.err")
treerc=$?
set -e
kidmeta=$worktreeparts/.limes/sessions/tree/agents/agent-1/meta.json
kidstatus=$(jq -r .status "$kidmeta")
kidstop=$(jq -r '.summary // ""' "$kidmeta")
rootstop=$(cat "$TMP/tree.err")
check "the tree ceiling stops the root" "1" "$treerc"
# The failing side's own record names 630; when the root's stop cancelled the child first,
# the root's stop does. Either way the number is the parent's and the child's spend.
shared=$(printf '%s\n%s\n' "$kidstop" "$rootstop" \
  | sed -n 's/.*budget (\([0-9]*\) micros).*/\1/p' | head -1)
check "the shared counter reports 630 to whoever stopped first" "630" "$shared"
check "the child did not finish as if it had its own budget" "yes" \
  "$(case $kidstatus in failed|cancelled) echo yes ;; *) echo no ;; esac)"
check "the root's stop names the budget or its turn ceiling" "yes" \
  "$(case $rootstop in *'reached the budget'*|*'stopped after 2 turns'*) echo yes ;; *) echo no ;; esac)"

# ---- a batch of commands runs concurrently and returns in input order ----------------
# The proof of concurrency is the intervals themselves, not a wall-clock total: each command
# appends its own start and end nanoseconds to a shared file around its `sleep 1`. Commands
# that ran one after another cannot overlap; commands that ran together must. A loaded machine
# can stretch the wall clock, so the only time check left is a generous sanity bound.
workbatch=$TMP/workbatch && mkdir -p "$workbatch"
cat > "$TMP/mockbatch.txt" <<'MOCK'
{"action":"exec","commands":[{"shell":"printf 'A start %s\\n' \"$(date +%s%N)\" >> overlap.log; sleep 1; printf 'A end %s\\n' \"$(date +%s%N)\" >> overlap.log; echo ALPHA","timeout_s":10},{"shell":"printf 'B start %s\\n' \"$(date +%s%N)\" >> overlap.log; sleep 1; printf 'B end %s\\n' \"$(date +%s%N)\" >> overlap.log; echo BETA","timeout_s":10}]}
{"action":"done","summary":"batch done"}
MOCK
started=$(date +%s%N)
(cd "$workbatch" && LIMES_MOCK="$TMP/mockbatch.txt" LIMES_HOME="$workbatch/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session batch "two commands at once" > "$TMP/batch.out" 2> "$TMP/batch.err")
finished=$(date +%s%N)
batch_ms=$(( (finished - started) / 1000000 ))
check "the batch's summary is reported" "batch done" "$(cat "$TMP/batch.out")"
# Count output lines only: the echoed command text contains the same words.
batch_hits=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workbatch/.limes/sessions/batch/transcript.json" | grep -cE '^(ALPHA|BETA)$' | tr -d ' ')
check "both batch results reached the transcript" "2" "$batch_hits"
a_start=$(awk '$1 == "A" && $2 == "start" { print $3 }' "$workbatch/overlap.log" 2>/dev/null | head -1)
a_end=$(awk '$1 == "A" && $2 == "end" { print $3 }' "$workbatch/overlap.log" 2>/dev/null | head -1)
b_start=$(awk '$1 == "B" && $2 == "start" { print $3 }' "$workbatch/overlap.log" 2>/dev/null | head -1)
b_end=$(awk '$1 == "B" && $2 == "end" { print $3 }' "$workbatch/overlap.log" 2>/dev/null | head -1)
overlap=no
if [ -n "$a_start" ] && [ -n "$a_end" ] && [ -n "$b_start" ] && [ -n "$b_end" ] \
  && [ "$b_start" -lt "$a_end" ] && [ "$a_start" -lt "$b_end" ]; then
  overlap=yes
fi
if [ "$overlap" = yes ]; then
  ok "the two batch commands overlapped in time"
else
  bad "the batch commands did not overlap: A [$a_start..$a_end] B [$b_start..$b_end]"
fi
if [ "$batch_ms" -lt 15000 ]; then
  ok "the batch finished without hanging (${batch_ms} ms, sanity bound 15 s)"
else
  bad "the batch took ${batch_ms} ms, past the 15 s sanity bound"
fi

# ---- the status footer the prompt promises is really there --------------------------
# Freehand gives the model a meter; a meter it cannot read is not a meter. Every observation
# must carry turn, message count, context, tokens, cost and elapsed time.
workfoot=$TMP/workfoot && mkdir -p "$workfoot"
cat > "$TMP/mockfoot.txt" <<'MOCK'
{"action":"exec","shell":"echo one","timeout_s":5}
{"action":"exec","shell":"echo two","timeout_s":5}
{"action":"done","summary":"footer tested"}
MOCK
(cd "$workfoot" && LIMES_MOCK="$TMP/mockfoot.txt" LIMES_HOME="$workfoot/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session foot "read your meter" > /dev/null 2>&1)
foot=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workfoot/.limes/sessions/foot/transcript.json")
case $foot in
  *'[turn 1 |'*) ok "the first observation carries a status footer" ;;
  *) bad "no status footer on the first observation: $foot" ;;
esac
case $foot in
  *'msgs | ctx '*' | $'*' in / '*' out | $'*) ok "the footer reports context, tokens and cost" ;;
  *) bad "the footer is missing fields: $foot" ;;
esac
case $foot in
  *'[turn 2 |'*) ok "the footer advances with the turn" ;;
  *) bad "the footer did not advance: $foot" ;;
esac
case $foot in
  *'| 0s]'*|*'| 1s]'*|*'[0-9]s]'*) ok "the footer reports elapsed time" ;;
  *) bad "the footer has no elapsed time" ;;
esac

# ---- the model manages its own memory by editing the transcript ---------------------
# No threshold compaction: the model deletes what it wants gone, and the edit survives.
workself=$TMP/workself && mkdir -p "$workself"
cat > "$TMP/mockself.txt" <<'MOCK'
{"action":"exec","shell":"echo step-one-marker","timeout_s":5}
{"action":"exec","shell":"jq 'del(.[2:4])' $LIMES_TRANSCRIPT > t.json && mv t.json $LIMES_TRANSCRIPT && echo pruned","timeout_s":10}
{"action":"exec","shell":"echo after-prune","timeout_s":5}
{"action":"done","summary":"self-managed"}
MOCK
(cd "$workself" && LIMES_MOCK="$TMP/mockself.txt" LIMES_HOME="$workself/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session self "manage your memory" > /dev/null 2>&1)
check "the transcript path is given to commands" "yes" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$workself/.limes/sessions/self/transcript.json" | grep -q 'pruned' && echo yes || echo no)"
if grep -q 'step-one-marker' "$workself/.limes/sessions/self/transcript.json" 2>/dev/null; then
  bad "the model's deletion of its own history was overwritten"
else
  ok "the model's edit to the transcript survived the session"
fi

# a full context is not pruned behind the model's back
worknothresh=$TMP/worknothresh && mkdir -p "$worknothresh"
cat > "$TMP/mocknothresh.txt" <<'MOCK'
{"action":"exec","shell":"seq 1 200 | sed 's/^/line /'","timeout_s":5}
{"action":"exec","shell":"seq 1 200 | sed 's/^/line /'","timeout_s":5}
{"action":"done","summary":"no threshold pruning"}
MOCK
(cd "$worknothresh" && LIMES_MOCK="$TMP/mocknothresh.txt" LIMES_HOME="$worknothresh/.limes" \
  LIMES_CTX_LIMIT=400 LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session big "fill the context" \
  > /dev/null 2>&1)
# system + task + two (assistant, observation) pairs: nothing was dropped behind its back.
check "a full context keeps every message the model left there" "6" \
  "$(jq 'length' "$worknothresh/.limes/sessions/big/transcript.json")"

# ---- every agent task must name the loop that runs it -------------------------------
# Which harness approaches a subtask is the model's decision, so it has to be explicit: a
# missing name is a rejected turn, not a silent default. The set is the operator's.
worksubh=$TMP/worksubh && mkdir -p "$worksubh"
cat > "$TMP/mocksubh.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","spec":"no harness child"}
{"action":"task","op":"spawn","kind":"agent","spec":"unknown harness child","harness":"nope"}
{"action":"task","op":"spawn","kind":"shell","spec":"true","harness":"minimal"}
{"action":"done","summary":"asked three bad questions"}
MOCK
(cd "$worksubh" && LIMES_MOCK="$TMP/mocksubh.txt" LIMES_HOME="$worksubh/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --allow-subagents --session subh "ask" \
  > /dev/null 2>&1)
subhnotes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$worksubh/.limes/sessions/subh/transcript.json")
case $subhnotes in
  *'an agent task needs a "harness"'*) ok "an agent task without a harness is refused" ;;
  *) bad "a harness-less agent task was accepted: $subhnotes" ;;
esac
case $subhnotes in
  *'unknown harness "nope"'*'this run offers: minimal'*) ok "an unknown harness is refused with the set" ;;
  *) bad "an unknown harness was not named with the offered set: $subhnotes" ;;
esac
case $subhnotes in
  *'a shell task has no harness of its own'*) ok "a shell task that names a harness is refused" ;;
  *) bad "a shell task was allowed to name a harness: $subhnotes" ;;
esac
check "no child session was created for the refused spawns" "no" \
  "$([ -d "$worksubh/.limes/sessions/subh/agents" ] && echo yes || echo no)"

# the prompt must teach the choice, and only when it is available
subhprompt=$(cd "$worksubh" && "$LIMES_BIN" prompt --allow-subagents 2>/dev/null)
case $subhprompt in
  *'"harness":"<one of the loops below>"'*) ok "the prompt asks for a harness on agent tasks" ;;
  *) bad "the prompt does not mention the harness field" ;;
esac
case $subhprompt in
  *'  - minimal: '*) ok "the prompt lists the harness the run offers" ;;
  *) bad "the prompt does not list the offered harness" ;;
esac

# ---- a second harness is a different loop, and the model picks it when it delegates ---
# The point of the set is that a subtask can be approached differently from the parent, so
# the run below delegates to the `plan` harness in the same session: a different component,
# the same five imports, its own record in the ledger.
if [ -f "$PLAN" ]; then
  workplan=$TMP/workplan && mkdir -p "$workplan"
  cat > "$TMP/mockplan.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","spec":"plan work","harness":"plan"}
{"action":"task","op":"spawn","kind":"agent","spec":"minimal work","harness":"minimal"}
{"action":"task","op":"wait","id":1,"timeout_s":30}
{"action":"task","op":"wait","id":2,"timeout_s":30}
{"action":"done","summary":"both loops ran"}
@key=plan work {"action":"exec","shell":"printf plan > which.txt","timeout_s":5}
@key=plan work {"action":"done","summary":"the plan loop finished"}
@key=minimal work {"action":"exec","shell":"printf minimal > which2.txt","timeout_s":5}
@key=minimal work {"action":"done","summary":"the minimal loop finished"}
MOCK
  (cd "$workplan" && LIMES_MOCK="$TMP/mockplan.txt" \
    LIMES_HARNESSES="plan=$PLAN" LIMES_HOME="$workplan/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
    "$LIMES_BIN" run --allow-subagents --session plan "use both loops" > /dev/null 2>&1)
  planmeta=$(find "$workplan/.limes/sessions/plan/agents" -name meta.json 2>/dev/null | sort | head -1)
  minimalmeta=$(find "$workplan/.limes/sessions/plan/agents" -name meta.json 2>/dev/null | sort | tail -1)
  check "the plan child ran to done" "done" "$(jq -r .status "$planmeta")"
  check "the minimal child ran to done" "done" "$(jq -r .status "$minimalmeta")"
  planprompt=$(jq -r '.[] | select(.role == "system") | .content' \
    "$(dirname "$planmeta")/transcript.json" 2>/dev/null)
  case $planprompt in
    *'You are running under the plan harness'*) ok "the plan child was given the plan policy" ;;
    *) bad "the plan child's prompt does not describe the plan harness" ;;
  esac
  minimalprompt=$(jq -r '.[] | select(.role == "system") | .content' \
    "$(dirname "$minimalmeta")/transcript.json" 2>/dev/null)
  case $minimalprompt in
    *'You are running under the plan harness'*) bad "the minimal child was given the plan policy" ;;
    *) ok "the minimal child was not given the plan policy" ;;
  esac
  ledger="$workplan/.limes/sessions/plan/log/tasks/index.jsonl"
  check "the ledger records which harness ran the plan child" "plan" \
    "$(jq -r 'select(.event == "start" and .kind == "agent") | .harness' "$ledger" | head -1)"
  # the record names the loop and its digest: evidence, not a label
  parentmeta="$workplan/.limes/sessions/plan/meta.json"
  check "the session record names its harness" "minimal" "$(jq -r .harness "$parentmeta")"
  if command -v sha256sum >/dev/null 2>&1; then
    check "the session record carries the component digest" "$(sha256sum "$AGENT" | cut -d' ' -f1)" \
      "$(jq -r .component_sha256 "$parentmeta")"
    check "a plan child's record carries the plan component's digest" \
      "$(sha256sum "$PLAN" | cut -d' ' -f1)" "$(jq -r .component_sha256 "$planmeta")"
  fi
  check "a plan child's record names the plan harness" "plan" "$(jq -r .harness "$planmeta")"
  check "a minimal child's record names the minimal harness" "minimal" "$(jq -r .harness "$minimalmeta")"

  # the same binary, loading neither: only the run's own loop exists
  oneprompt=$(cd "$workplan" && LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" prompt --allow-subagents 2>/dev/null)
  case $oneprompt in
    *'  - plan: '*) bad "the prompt lists a harness that was not loaded" ;;
    *) ok "without LIMES_HARNESSES only the run's own loop is offered" ;;
  esac
else
  printf 'skip the plan harness: %s is missing (run just kernel)\n' "$PLAN"
fi

# ---- sub-agents: the model spawns another instance of itself ------------------------
# Each sub-agent gets its own session directory and its own transcript; the model holds a
# handle and decides when to wait or cancel. Depth is capped so a spawn cannot recurse.
worksub=$TMP/worksub && mkdir -p "$worksub"
cat > "$TMP/mocksub.txt" <<'MOCK'
{"action":"subagent","op":"spawn","task":"child work","harness":"minimal"}
{"action":"subagent","op":"wait","id":1,"timeout_s":30}
{"action":"task","op":"all"}
{"action":"done","summary":"parent collected the child"}
@key=child work {"action":"subagent","op":"spawn","task":"grandchild","harness":"minimal"}
@key=child work {"action":"done","summary":"the child did its work"}
MOCK
(cd "$worksub" && LIMES_MOCK="$TMP/mocksub.txt" LIMES_MAX_SUBAGENT_DEPTH=1 \
  LIMES_HOME="$worksub/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session sub "spawn a child" > "$TMP/sub.out" 2> "$TMP/sub.err")
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$worksub/.limes/sessions/sub/transcript.json")
case $notes in
  *'[task 1] running; at '*) ok "spawning a sub-agent returns a handle at once" ;;
  *) bad "no task handle in the transcript: $notes" ;;
esac
case $notes in
  *'task 1 finished:'*) ok "wait reports the sub-agent's result" ;;
  *) bad "wait did not report the sub-agent's result: $notes" ;;
esac
case $notes in
  *'#1 finished: the child did its work at $LIMES_SESSION_DIR/agents/agent-1'*) ok "task all shows a finished agent task with its session path" ;;
  *) bad "task all did not show the agent task's session path: $notes" ;;
esac
child=$(find "$worksub/.limes/sessions/sub/agents" -name meta.json 2>/dev/null | head -1)
if [ -n "$child" ]; then
  ok "a sub-agent gets its own session directory"
  check "the sub-agent's own run finished" "done" "$(jq -r .status "$child")"
else
  bad "the sub-agent left no session directory"
fi
# depth 1 means a child may not spawn further
childt=$(find "$worksub/.limes/sessions/sub/agents" -name transcript.json 2>/dev/null | head -1)
case $(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' "$childt" 2>/dev/null) in
  *'cannot nest deeper'*) ok "the nesting depth is capped" ;;
  *) bad "a sub-agent spawned past the depth cap" ;;
esac

# cancelling a sub-agent stops it and the commands it owns
workcancel2=$TMP/workcancel2 && mkdir -p "$workcancel2"
cat > "$TMP/mocksubcancel.txt" <<'MOCK'
{"action":"subagent","op":"spawn","task":"slow child","harness":"minimal"}
{"action":"exec","shell":"sleep 2","timeout_s":10}
{"action":"subagent","op":"cancel","id":1}
{"action":"subagent","op":"poll","id":1}
{"action":"done","summary":"cancelled the child"}
@key=slow child {"action":"exec","shell":"sleep 5","timeout_s":30}
@key=slow child {"action":"done","summary":"never"}
MOCK
(cd "$workcancel2" && LIMES_MOCK="$TMP/mocksubcancel.txt" LIMES_MAX_SUBAGENT_DEPTH=1 \
  LIMES_HOME="$workcancel2/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session subcancel "cancel a child" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workcancel2/.limes/sessions/subcancel/transcript.json")
case $notes in
  *'task 1 cancelled'*) ok "cancel marks the task cancelled" ;;
  *) bad "cancel did not take effect: $notes" ;;
esac
# and nothing is left running
leftover=0
for m in $(find "$workcancel2/.limes/sessions/subcancel/agents" -name meta.json 2>/dev/null); do
  st=$(jq -r .status "$m")
  [ "$st" = "running" ] && leftover=$((leftover + 1))
done
check "no sub-agent is left marked running" "0" "$leftover"

# a session ending takes its sub-agents with it
workleak2=$TMP/workleak2 && mkdir -p "$workleak2"
cat > "$TMP/mocksubleak.txt" <<'MOCK'
{"action":"subagent","op":"spawn","task":"lingering child","harness":"minimal"}
{"action":"done","summary":"left a child running"}
@key=lingering child {"action":"exec","shell":"sleep 5","timeout_s":30}
@key=lingering child {"action":"done","summary":"never"}
MOCK
(cd "$workleak2" && LIMES_MOCK="$TMP/mocksubleak.txt" LIMES_MAX_SUBAGENT_DEPTH=1 \
  LIMES_HOME="$workleak2/.limes" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session subleak "leave a child" > /dev/null 2>&1)
leaked=0
for m in $(find "$workleak2/.limes/sessions/subleak/agents" -name meta.json 2>/dev/null); do
  [ "$(jq -r .status "$m")" = "running" ] && leaked=$((leaked + 1))
done
check "a session stops its sub-agents when it ends" "0" "$leaked"

# ---- a stop request only stops the command that is running --------------------------
# `stop` is a brake for whatever runs *now*. Left over between turns it must not kill the
# next command before it starts, and the watcher that implements it must not outlive it -
# a leftover watcher polls forever and later signals a pgid that may belong to something else.
workstop2=$TMP/workstop2 && mkdir -p "$workstop2/.limes/sessions/stale"
: > "$workstop2/.limes/sessions/stale/stop"
cat > "$TMP/mockstopstale.txt" <<'MOCK'
{"action":"exec","shell":"sleep 0.2; echo ran-anyway","timeout_s":10}
{"action":"done","summary":"survived the stale stop"}
MOCK
(cd "$workstop2" && LIMES_MOCK="$TMP/mockstopstale.txt" LIMES_HOME="$workstop2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stale "ignore the old brake" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstop2/.limes/sessions/stale/transcript.json")
case $notes in
  *'ran-anyway'*) ok "a stale stop request does not kill the next command" ;;
  *) bad "a stale stop request killed the next command: $notes" ;;
esac
check "the host pid file is removed when the run ends" "no" \
  "$([ -f "$workstop2/.limes/sessions/stale/host.pid" ] && echo yes || echo no)"

# a job that finishes early must not be marked cancelled by its own deadline timer later
workearly=$TMP/workearly && mkdir -p "$workearly"
cat > "$TMP/mockearly.txt" <<'MOCK'
{"action":"exec","shell":"echo quick","background":true,"timeout_s":1}
{"action":"exec","shell":"sleep 2","timeout_s":10}
{"action":"job","op":"poll","id":1}
{"action":"done","summary":"early job started"}
MOCK
(cd "$workearly" && LIMES_MOCK="$TMP/mockearly.txt" LIMES_HOME="$workearly/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session early "job that ends early" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workearly/.limes/sessions/early/transcript.json")
case $notes in
  *'task 1 exited'*|*'task 1 running'*) ok "an early-finishing job is reported as it ended" ;;
  *'task 1 cancelled'*) bad "an early-finishing job was reported cancelled" ;;
  *) ok "the job's state was reported: $notes" ;;
esac

# ---- sub-agents are opt-in ----------------------------------------------------------
# A second model loop should be a decision, not a discovery: without --allow-subagents the
# prompt does not mention them and spawn is refused with a reason. The old environment
# variable is ignored on purpose — an inherited environment must not start a model loop.
workoff=$TMP/workoff && mkdir -p "$workoff"
cat > "$TMP/mockoff.txt" <<'MOCK'
{"action":"subagent","op":"spawn","task":"child work","harness":"minimal"}
{"action":"done","summary":"tried to spawn"}
MOCK
(cd "$workoff" && LIMES_MOCK="$TMP/mockoff.txt" LIMES_HOME="$workoff/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session off "try a child" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workoff/.limes/sessions/off/transcript.json")
case $notes in
  *'sub-agents are not available'*) ok "spawning is refused when sub-agents are off" ;;
  *) bad "spawn was not refused with a reason: $notes" ;;
esac
case $notes in
  *'[task 1]'*) bad "a sub-agent ran even though the feature is off" ;;
  *) ok "no sub-agent was started while the feature is off" ;;
esac
case $notes in
  *'LIMES_SUBAGENTS'*) bad "the refusal leaked the switch's name to the model" ;;
  *) ok "the refusal does not name the switch" ;;
esac
check "no sub-agent session was created" "no" \
  "$([ -d "$workoff/.limes/sessions/off/agents" ] && echo yes || echo no)"

# the same refusal must hold for the current action shape, and for an explicit "off"
workoff2=$TMP/workoff2 && mkdir -p "$workoff2"
cat > "$TMP/mockoff2.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"agent","spec":"child work","harness":"minimal"}
{"action":"done","summary":"tried the new shape"}
MOCK
(cd "$workoff2" && LIMES_MOCK="$TMP/mockoff2.txt" LIMES_HOME="$workoff2/.limes" LIMES_SUBAGENTS=1 \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session off2 "try again" > /dev/null 2>&1)
notes2=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workoff2/.limes/sessions/off2/transcript.json")
case $notes2 in
  *'sub-agents are not available'*) ok "LIMES_SUBAGENTS in the environment no longer enables it" ;;
  *) bad "the environment variable still enabled a sub-agent: $notes2" ;;
esac
check "an environment-enabled run still created no sub-agent session" "no" \
  "$([ -d "$workoff2/.limes/sessions/off2/agents" ] && echo yes || echo no)"

# and the prompt must not teach the capability at all
prompt_off=$(cd "$workoff2" && LIMES_SUBAGENTS=1 "$LIMES_BIN" prompt 2>/dev/null)
case $prompt_off in
  *'"kind":"agent"'*) bad "the model-facing prompt still mentions agent tasks when they are off" ;;
  *) ok "the prompt does not mention agent tasks when they are off" ;;
esac

# ---- a sub-agent can be given its own working directory ----------------------------
# Two agents doing read-modify-write in one directory lose updates silently (measured: a
# 200-increment counter ended at 101). `workdir` is the lever that prevents it.
workiso=$TMP/workiso && mkdir -p "$workiso" && echo 0 > "$workiso/counter.txt"
cat > "$TMP/mockiso.txt" <<'MOCK'
{"action":"subagent","op":"spawn","task":"increment a","workdir":"work/a","harness":"minimal"}
{"action":"subagent","op":"spawn","task":"increment b","workdir":"work/b","harness":"minimal"}
{"action":"subagent","op":"wait","id":1,"timeout_s":60}
{"action":"subagent","op":"wait","id":2,"timeout_s":60}
{"action":"done","summary":"isolated workers done"}
@key=increment a {"action":"exec","shell":"echo 0 > counter.txt; for i in $(seq 1 50); do n=$(cat counter.txt); echo $((n+1)) > counter.txt; done","timeout_s":60}
@key=increment a {"action":"done","summary":"a done"}
@key=increment b {"action":"exec","shell":"echo 0 > counter.txt; for i in $(seq 1 50); do n=$(cat counter.txt); echo $((n+1)) > counter.txt; done","timeout_s":60}
@key=increment b {"action":"done","summary":"b done"}
MOCK
(cd "$workiso" && LIMES_MOCK="$TMP/mockiso.txt" LIMES_MAX_SUBAGENT_DEPTH=1 \
  LIMES_HOME="$workiso/.limes" LIMES_WORKDIR="$workiso" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --allow-subagents --session iso "two isolated workers" > /dev/null 2>&1)
check "a sub-agent works in the directory it was given (a)" "50" \
  "$(cat "$workiso/work/a/counter.txt" 2>/dev/null)"
check "a sub-agent works in the directory it was given (b)" "50" \
  "$(cat "$workiso/work/b/counter.txt" 2>/dev/null)"
check "the parent's own directory is untouched" "0" "$(cat "$workiso/counter.txt")"

# ---- a timed-out command takes its process tree with it -----------------------------
# The deadline kills the command's whole process group, not just the shell it spawned:
# otherwise the model is told "stopped" while `make` keeps writing the workdir.
workkill=$TMP/workkill && mkdir -p "$workkill"
cat > "$TMP/mockkill.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'echo before-timeout; sleep 300 & echo $! > gc.pid; wait'","timeout_s":1}
{"action":"done","summary":"deadline tested"}
MOCK
started=$(date +%s%N)
(cd "$workkill" && LIMES_MOCK="$TMP/mockkill.txt" LIMES_HOME="$workkill/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session kill "plant a child" \
  > "$TMP/kill.out" 2> "$TMP/kill.err")
finished=$(date +%s%N)
kill_ms=$(( (finished - started) / 1000000 ))
check "the run continued past the timed-out command" "deadline tested" "$(cat "$TMP/kill.out")"
gc=$(cat "$workkill/gc.pid" 2>/dev/null || echo "")
if [ -z "$gc" ]; then
  bad "the command never recorded its grandchild"
else
  state=$(grandchild_state "$workkill")
  case $state in
    GONE|Z) ok "the whole process group was killed (grandchild $state)" ;;
    *) bad "the grandchild survived the deadline (state $state)"; pkill -9 -f 'sleep 300' 2>/dev/null || true ;;
  esac
fi
if [ "$kill_ms" -lt 6000 ]; then
  ok "the deadline returned promptly (${kill_ms} ms for a 1s timeout)"
else
  bad "the deadline took ${kill_ms} ms for a 1s timeout"
fi
kill_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workkill/.limes/sessions/kill/transcript.json")
case $kill_notes in
  *'before-timeout'*) ok "a timed-out command keeps the output it printed before the deadline" ;;
  *) bad "the deadline dropped the partial output: $kill_notes" ;;
esac
case $kill_notes in
  *'[killed after 1s timeout]'*'[exit 124]'*) ok "the timed-out command reports the deadline marker and exit 124" ;;
  *) bad "the timeout marker or exit code is missing: $kill_notes" ;;
esac

# ---- model commands do not inherit the host's stdin --------------------------------
# Plain and batch exec (unlike watched/background) used to inherit stdin; with stdin closed a
# command that reads gets EOF, and the host input is not consumed.
workstdin=$TMP/workstdin && mkdir -p "$workstdin"
cat > "$TMP/mockstdin.txt" <<'MOCK'
{"action":"exec","shell":"if read line; then echo read:$line; else echo eof; fi","timeout_s":5}
{"action":"done","summary":"stdin tested"}
MOCK
(cd "$workstdin" && printf 'host-input\n' | LIMES_MOCK="$TMP/mockstdin.txt" LIMES_HOME="$workstdin/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stdin "read nothing" > /dev/null 2>&1)
stdin_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstdin/.limes/sessions/stdin/transcript.json")
case $stdin_notes in
  *'eof'*) ok "plain exec gets EOF on stdin instead of the host's input" ;;
  *) bad "plain exec inherited the host's stdin: $stdin_notes" ;;
esac

# ---- a shell task runs in its own workdir, and its log is readable from the model -----
# The protocol accepts workdir for both task kinds and the prompt promises both; a shell
# task used to ignore it. The log path is relative to the session directory, so the handle
# and the wait line must name the $LIMES_SESSION_DIR form the model's shell can read.
worktaskwd=$TMP/worktaskwd && mkdir -p "$worktaskwd"
real_worktaskwd=$(cd "$worktaskwd" && pwd -P)
cat > "$TMP/mocktaskwd.txt" <<'MOCK'
{"action":"exec","shell":"printf '%s\n%s\n' \"$PWD\" \"$LIMES_WORKDIR\" > plain-where.txt; echo plain-workdir-marker","timeout_s":5}
{"action":"task","op":"spawn","kind":"shell","spec":"printf '%s\n%s\n' \"$PWD\" \"$LIMES_WORKDIR\" > where.txt; echo task-output-marker","workdir":"sub","timeout_s":10}
{"action":"task","op":"wait","id":1,"timeout_s":10}
{"action":"exec","shell":"cat \"$LIMES_SESSION_DIR/log/tasks/1.out\"","timeout_s":5}
{"action":"done","summary":"workdir task tested"}
MOCK
(cd "$worktaskwd" && env -u LIMES_WORKDIR LIMES_MOCK="$TMP/mocktaskwd.txt" LIMES_HOME="$worktaskwd/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session taskwd "run in a subdirectory" > /dev/null 2>&1)
check "a shell task runs in the workdir it was given" "yes" \
  "$([ -f "$worktaskwd/sub/where.txt" ] && echo yes || echo no)"
check "the shell task did not run in the parent workdir" "no" \
  "$([ -f "$worktaskwd/where.txt" ] && echo yes || echo no)"
check "plain exec sets \$LIMES_WORKDIR to its working directory" \
  "$real_worktaskwd|$real_worktaskwd" \
  "$(sed -n 1p "$worktaskwd/plain-where.txt" 2>/dev/null || true)|$(sed -n 2p "$worktaskwd/plain-where.txt" 2>/dev/null || true)"
check "a shell task's \$LIMES_WORKDIR is the workdir it was given" \
  "$real_worktaskwd/sub|$real_worktaskwd/sub" \
  "$(sed -n 1p "$worktaskwd/sub/where.txt" 2>/dev/null || true)|$(sed -n 2p "$worktaskwd/sub/where.txt" 2>/dev/null || true)"
taskwd_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$worktaskwd/.limes/sessions/taskwd/transcript.json")
case $taskwd_notes in
  *'task 1 exited with code 0; log $LIMES_SESSION_DIR/log/tasks/1.out'*) ok "the task log path is shown where a command can read it" ;;
  *) bad "the task log path is not readable from the model's shell: $taskwd_notes" ;;
esac
case $taskwd_notes in
  *'task-output-marker'*) ok "the model can read a task's log through its displayed path" ;;
  *) bad "the task log was not readable through the displayed path: $taskwd_notes" ;;
esac
taskwd_journal_workdir=$(jq -r 'select(.kind == "task.requested") | .data.workdir' \
  "$worktaskwd/.limes/sessions/taskwd/journal.jsonl" 2>/dev/null | head -n 1)
check "journal task.requested carries the requested workdir" "sub" "$taskwd_journal_workdir"

# ---- a task workdir cannot escape the session workdir ---------------------------------
# The bwrap mount view relies on the workdir being a subdirectory of the session workdir:
# an absolute path outside it, or `..`, would bind the session root or another host
# directory read-write. Both shell and agent tasks reject it before creating anything.
workescape=$TMP/workescape && mkdir -p "$workescape"
escape_abs=$TMP/escape-abs
cat > "$TMP/mockescape.txt" <<MOCK
{"action":"task","op":"spawn","kind":"shell","spec":"echo escaped > escaped.txt","workdir":"../escape","timeout_s":10}
{"action":"task","op":"spawn","kind":"shell","spec":"echo escaped > escaped.txt","workdir":"$escape_abs","timeout_s":10}
{"action":"task","op":"spawn","kind":"agent","spec":"kid","workdir":"../escape","harness":"minimal"}
{"action":"done","summary":"escape rejected"}
MOCK
(cd "$workescape" && env -u LIMES_WORKDIR LIMES_MOCK="$TMP/mockescape.txt" LIMES_HOME="$workescape/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --allow-subagents --session escape "reject escapes" > /dev/null 2>&1)
escape_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workescape/.limes/sessions/escape/transcript.json")
check "escaping shell and agent workdirs are rejected" "3" \
  "$(printf '%s' "$escape_notes" | grep -cE "must not contain '\.\.'|must stay inside the task working directory")"
escape_side_effects=no
if [ -e "$TMP/escape" ] || [ -e "$escape_abs" ] || [ -e "$workescape/escaped.txt" ] \
   || [ -e "$workescape/.limes/sessions/escape/log/tasks/1.out" ]; then
  escape_side_effects=yes
fi
check "an escaping workdir creates no directory, task log or file" "no" "$escape_side_effects"
escape_rows=no
if [ -e "$workescape/.limes/sessions/escape/agents" ] \
   || grep -q '"kind":"task.started"' "$workescape/.limes/sessions/escape/journal.jsonl" 2>/dev/null; then
  escape_rows=yes
fi
check "a rejected workdir starts no task and creates no agent session" "no" "$escape_rows"

# ---- unsupported fields are rejected, not silently dropped -----------------------------
workfields=$TMP/workfields && mkdir -p "$workfields"
cat > "$TMP/mockfields.txt" <<'MOCK'
{"action":"exec","shell":"echo ran > workdir-ran.txt","workdir":"sub","timeout_s":5}
{"action":"exec","shell":"echo ran > env-ran.txt","env":{"A":"1"},"timeout_s":5}
{"action":"exec","commands":[{"shell":"echo ran > batch-ran.txt","stop_on":"x"}]}
{"action":"exec","commands":[{"shell":"echo ran > mix-ran.txt","background":true},{"shell":"echo ran > mix-fg-ran.txt"}]}
{"action":"task","op":"spawn","kind":"shell","spec":"echo ran > task-ran.txt","stop_on":"x","timeout_s":5}
{"action":"task","op":"all","workdir":"x"}
{"action":"done","summary":"fields rejected"}
MOCK
(cd "$workfields" && env -u LIMES_WORKDIR LIMES_MOCK="$TMP/mockfields.txt" LIMES_HOME="$workfields/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session fields "reject unsupported fields" > /dev/null 2>&1)
fields_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workfields/.limes/sessions/fields/transcript.json")
fields_ok=yes
for phrase in 'bad-workdir: exec has no workdir field' 'bad-env: exec has no env field' \
  'bad-batch-watch: command 0: stop_on, hang_s and stream apply only to a single foreground exec' \
  'bad-batch-mix: a batch is either all background or all foreground; mixed batches are rejected' \
  'bad-task-watch: a task has no output watcher' \
  'bad-workdir: workdir belongs on a task spawn, not on op all'; do
  case $fields_notes in
    *"$phrase"*) ;;
    *) fields_ok=no ;;
  esac
done
check "unsupported exec/batch/task fields are rejected with reasons" "yes" "$fields_ok"
fields_ran=no
for f in workdir-ran.txt env-ran.txt batch-ran.txt mix-ran.txt mix-fg-ran.txt task-ran.txt; do
  [ -e "$workfields/$f" ] && fields_ran=yes
done
check "a rejected field's command did not run" "no" "$fields_ran"

# ---- batch: stdin EOF and timeout partial output --------------------------------------
workbatch=$TMP/workbatch && mkdir -p "$workbatch"
cat > "$TMP/mockbatch.txt" <<'MOCK'
{"action":"exec","commands":[{"shell":"printf '%s' \"$(cat)\" > batch-stdin.txt; echo batch-stdin-marker","timeout_s":5},{"shell":"echo batch-before-timeout; sleep 300","timeout_s":1}]}
{"action":"done","summary":"batch tested"}
MOCK
(cd "$workbatch" && printf 'host-batch-input\n' | env -u LIMES_WORKDIR LIMES_MOCK="$TMP/mockbatch.txt" LIMES_HOME="$workbatch/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session batch "batch stdin and timeout" > /dev/null 2>&1)
batch_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workbatch/.limes/sessions/batch/transcript.json")
check "a batch command gets EOF on stdin instead of the host's input" "0" \
  "$(wc -c < "$workbatch/batch-stdin.txt" 2>/dev/null | tr -d ' ')"
case $batch_notes in
  *'batch-before-timeout'*) ok "a timed-out batch command keeps its partial output" ;;
  *) bad "a timed-out batch command lost its partial output: $batch_notes" ;;
esac
case $batch_notes in
  *'[killed after 1s timeout]'*'[exit 124]'*) ok "a timed-out batch command reports the deadline marker and exit 124" ;;
  *) bad "a timed-out batch command did not report marker + exit 124: $batch_notes" ;;
esac

# ---- an all-background batch starts every command as its own task ---------------------
workbatchbg=$TMP/workbatchbg && mkdir -p "$workbatchbg"
cat > "$TMP/mockbatchbg.txt" <<'MOCK'
{"action":"exec","commands":[{"shell":"echo batch-one; sleep 0.2","background":true,"timeout_s":10},{"shell":"echo batch-two; sleep 0.2","background":true,"timeout_s":10}]}
{"action":"task","op":"wait","id":1,"timeout_s":20}
{"action":"task","op":"wait","id":2,"timeout_s":20}
{"action":"task","op":"all"}
{"action":"done","summary":"batch background tested"}
MOCK
(cd "$workbatchbg" && env -u LIMES_WORKDIR LIMES_MOCK="$TMP/mockbatchbg.txt" LIMES_HOME="$workbatchbg/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session batchbg "batch background" > /dev/null 2>&1)
bg_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workbatchbg/.limes/sessions/batchbg/transcript.json")
bg_handles=$(printf '%s\n' "$bg_notes" | grep -c '^\[task [0-9]*\] at ' || true)
bg_logs=no
[ "$(cat "$workbatchbg/.limes/sessions/batchbg/log/tasks/1.out" 2>/dev/null)" = "batch-one" ] \
  && [ "$(cat "$workbatchbg/.limes/sessions/batchbg/log/tasks/2.out" 2>/dev/null)" = "batch-two" ] \
  && bg_logs=yes
check "an all-background batch starts every command as a task and both run" "2|yes" "$bg_handles|$bg_logs"
bg_all=$(printf '%s\n' "$bg_notes" | grep -c '^#[12] exited with code 0; log \$LIMES_SESSION_DIR/log/tasks/[12].out$' || true)
check "task all lists both batch tasks with their log paths" "2" "$bg_all"

# ---- a background exec rejects stop fields instead of dropping them -------------------
workbgstop=$TMP/workbgstop && mkdir -p "$workbgstop"
cat > "$TMP/mockbgstop.txt" <<'MOCK'
{"action":"exec","shell":"echo should-not-run","background":true,"stop_on":"should-not-run","timeout_s":5}
{"action":"done","summary":"background stop rejected"}
MOCK
(cd "$workbgstop" && LIMES_MOCK="$TMP/mockbgstop.txt" LIMES_HOME="$workbgstop/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session bgstop "reject a background stop" > /dev/null 2>&1)
bgstop_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workbgstop/.limes/sessions/bgstop/transcript.json")
case $bgstop_notes in
  *'bad-background: background work is a plain shell task'*) ok "background exec with stop_on is rejected with a reason" ;;
  *) bad "background exec silently accepted stop_on: $bgstop_notes" ;;
esac
check "the rejected background command did not run" "no" \
  "$([ -f "$workbgstop/.limes/sessions/bgstop/log/tasks/1.out" ] && echo yes || echo no)"

# ---- background jobs: the model gets a handle, the host owns the process -------------
workjobs=$TMP/workjobs && mkdir -p "$workjobs"
cat > "$TMP/mockjobs.txt" <<'MOCK'
{"action":"exec","shell":"for i in 1 2 3; do echo part $i; sleep 0.3; done","background":true,"timeout_s":30}
{"action":"job","op":"poll","id":1}
{"action":"task","op":"all"}
{"action":"exec","shell":"sleep 1","timeout_s":5}
{"action":"job","op":"poll","id":1}
{"action":"job","op":"wait","id":1,"timeout_s":20}
{"action":"task","op":"all"}
{"action":"done","summary":"jobs tested"}
MOCK
started=$(date +%s%N)
(cd "$workjobs" && LIMES_MOCK="$TMP/mockjobs.txt" LIMES_HOME="$workjobs/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session jobs "use a job" > "$TMP/jobs.out" 2> "$TMP/jobs.err")
finished=$(date +%s%N)
jobs_ms=$(( (finished - started) / 1000000 ))
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workjobs/.limes/sessions/jobs/transcript.json")
case $notes in
  *'[task 1] running'*) ok "spawning a background command returns a handle" ;;
  *) bad "no job handle in the transcript: $notes" ;;
esac
case $notes in
  *'task 1 running'*) ok "poll reports a running task" ;;
  *) bad "poll did not report the job running: $notes" ;;
esac
case $notes in
  *'#1 running at $LIMES_SESSION_DIR/log/tasks/1.out'*) ok "task all shows a running task with its log path" ;;
  *) bad "task all did not show the running task's path: $notes" ;;
esac
case $notes in
  *'task 1 exited with code 0'*) ok "wait reports how the task ended" ;;
  *) bad "wait did not report the exit: $notes" ;;
esac
check "the task's log carries its output" "part 3" \
  "$(tail -n 1 "$workjobs/.limes/sessions/jobs/log/tasks/1.out" 2>/dev/null)"
check "the background command did not block the turn" "yes" \
  "$([ "$jobs_ms" -lt 6000 ] && echo yes || echo no)"
all_once=$(printf '%s\n' "$notes" | grep -c '^#1 exited with code 0; log \$LIMES_SESSION_DIR/log/tasks/1.out$')
all_dup=$(printf '%s\n' "$notes" | grep -c 'log/tasks/1.out at ' || true)
check "task all names a finished shell task's log path once" "1|0" "$all_once|$all_dup"

# cancel kills the whole process group, grandchildren included
workcancel=$TMP/workcancel && mkdir -p "$workcancel"
cat > "$TMP/mockcancel.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'sleep 300 & echo $! > gc.pid; wait'","background":true,"timeout_s":60}
{"action":"exec","shell":"sleep 1","timeout_s":5}
{"action":"job","op":"cancel","id":1}
{"action":"task","op":"all"}
{"action":"done","summary":"cancel tested"}
MOCK
(cd "$workcancel" && LIMES_MOCK="$TMP/mockcancel.txt" LIMES_HOME="$workcancel/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session cancel "cancel a job" > "$TMP/cancel.out" 2> "$TMP/cancel.err")
gc=$(cat "$workcancel/gc.pid" 2>/dev/null || echo "")
if [ -z "$gc" ]; then
  bad "the background command never recorded its grandchild"
else
  state=$(grandchild_state "$workcancel")
  case $state in
    GONE|Z) ok "cancel killed the job's process group (grandchild $state)" ;;
    *) bad "cancel left the grandchild running (state $state)"; pkill -9 -f 'sleep 300' 2>/dev/null || true ;;
  esac
fi

cancel_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workcancel/.limes/sessions/cancel/transcript.json")
case $cancel_notes in
  *'#1 cancelled at $LIMES_SESSION_DIR/log/tasks/1.out'*) ok "task all shows a cancelled task with its log path" ;;
  *) bad "task all did not show the cancelled task's path: $cancel_notes" ;;
esac
cancel_timed_out=$(jq -r 'select(.kind == "task.finished") | .data.timed_out // "absent"' \
  "$workcancel/.limes/sessions/cancel/journal.jsonl" 2>/dev/null | head -n 1)
cancel_ledger_timed_out=$(jq -r 'select(.event == "end" and .id == 1) | .timed_out // "absent"' \
  "$workcancel/.limes/sessions/cancel/log/tasks/index.jsonl" 2>/dev/null | tail -n 1)
check "an explicit cancel records no timed_out in journal or task ledger" "absent|absent" \
  "$cancel_timed_out|$cancel_ledger_timed_out"
cancel_log="$workcancel/.limes/sessions/cancel/log/tasks/1.out"
check "an explicit cancel leaves no timeout marker in the task log" "no" \
  "$(grep -q '\[killed after ' "$cancel_log" 2>/dev/null && echo yes || echo no)"

# a job's own deadline kills it without anyone polling; `task all` alone observes the
# terminal and records the journal/ledger facts (timeout included)
workdead=$TMP/workdead && mkdir -p "$workdead"
cat > "$TMP/mockdead.txt" <<'MOCK'
{"action":"exec","shell":"echo before-task-timeout; sleep 300","background":true,"timeout_s":1}
{"action":"exec","shell":"sleep 2","timeout_s":10}
{"action":"task","op":"all"}
{"action":"done","summary":"deadline tested"}
MOCK
(cd "$workdead" && LIMES_MOCK="$TMP/mockdead.txt" LIMES_HOME="$workdead/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session dead "job deadline" > "$TMP/dead.out" 2> "$TMP/dead.err")
check "a job deadline cancels it on its own (observed through task all)" "yes" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$workdead/.limes/sessions/dead/transcript.json" | grep -q '#1 cancelled at' && echo yes || echo no)"
dead_log="$workdead/.limes/sessions/dead/log/tasks/1.out"
check "a timed-out task log keeps its partial output" "yes" \
  "$(grep -q 'before-task-timeout' "$dead_log" 2>/dev/null && echo yes || echo no)"
check "a timed-out task log has output then marker, without a blank line" "1|[killed after 1s timeout]" \
  "$(wc -l < "$dead_log" 2>/dev/null | tr -d ' ')|$(tail -n 1 "$dead_log" 2>/dev/null || true)"
dead_timed_out=$(jq -r 'select(.kind == "task.finished") | .data.timed_out // false' \
  "$workdead/.limes/sessions/dead/journal.jsonl" 2>/dev/null | head -n 1)
dead_ledger_timed_out=$(jq -r 'select(.event == "end" and .id == 1) | .timed_out // false' \
  "$workdead/.limes/sessions/dead/log/tasks/index.jsonl" 2>/dev/null | tail -n 1)
check "a timed-out task records timed_out in journal and task ledger" "true|true" \
  "$dead_timed_out|$dead_ledger_timed_out"

# a session never leaves a live job behind
workleak=$TMP/workleak && mkdir -p "$workleak"
cat > "$TMP/mockleak.txt" <<'MOCK'
{"action":"exec","shell":"sleep 300","background":true,"timeout_s":600}
{"action":"done","summary":"left one running"}
MOCK
before=$(ps -eo cmd --no-headers | awk '$1=="sleep" && $2=="300"' | wc -l | tr -d ' ')
(cd "$workleak" && LIMES_MOCK="$TMP/mockleak.txt" LIMES_HOME="$workleak/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session leak "leave a job" > "$TMP/leak.out" 2> "$TMP/leak.err")
# Reclaiming is asynchronous: the host sends the signal and then reaps. A busy CI runner can
# take longer than 0.5 s, so poll for up to 5 s instead of treating one sample as the verdict.
after=$before
i=0
while [ "$i" -lt 50 ]; do
  after=$(ps -eo cmd --no-headers | awk '$1=="sleep" && $2=="300"' | wc -l | tr -d ' ')
  [ "$after" -le "$before" ] && break
  sleep 0.1
  i=$((i + 1))
done
check "the session reclaimed its background jobs" "$before" "$after"

# an unknown id is an error, not a lie
workunknown=$TMP/workunknown && mkdir -p "$workunknown"
cat > "$TMP/mockunknown.txt" <<'MOCK'
{"action":"job","op":"poll","id":99}
{"action":"done","summary":"unknown tested"}
MOCK
(cd "$workunknown" && LIMES_MOCK="$TMP/mockunknown.txt" LIMES_HOME="$workunknown/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session unknown "poll nothing" > /dev/null 2>&1)
check "an unknown task id is a typed error" "yes" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$workunknown/.limes/sessions/unknown/transcript.json" | grep -q 'unknown task 99' && echo yes || echo no)"

# ---- what a task ended as survives the process -------------------------------------
# The handle is process-local; the record is not. A resumed session must be able to read how
# its background work ended instead of being told the id never existed.
workdur=$TMP/workdur && mkdir -p "$workdur"
cat > "$TMP/mockdur1.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"shell","spec":"echo done-work","timeout_s":10}
{"action":"task","op":"wait","id":1,"timeout_s":10}
{"action":"done","summary":"first run"}
MOCK
cat > "$TMP/mockdur2.txt" <<'MOCK'
{"action":"task","op":"poll","id":1}
{"action":"done","summary":"second run"}
MOCK
(cd "$workdur" && LIMES_MOCK="$TMP/mockdur1.txt" LIMES_HOME="$workdur/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session dur "start the work" > /dev/null 2>&1)
(cd "$workdur" && LIMES_MOCK="$TMP/mockdur2.txt" LIMES_HOME="$workdur/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session dur "ask again" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workdur/.limes/sessions/dur/transcript.json")
case $notes in
  *'task 1 exited with code 0'*) ok "a resumed session still knows how its task ended" ;;
  *) bad "the task's outcome was lost across the restart: $(printf '%s' "$notes" | tail -2)" ;;
esac

# ---- a task cut off by a crash is "unfinished", not "unknown" -----------------------
# The record says the process died mid-task; saying "never existed" would be a lie about work
# the model asked for, and the log file may still hold its output.
workcrash=$TMP/workcrash && mkdir -p "$workcrash"
cat > "$TMP/mockcrash1.txt" <<'MOCK'
{"action":"task","op":"spawn","kind":"shell","spec":"echo $$ > t.pid; exec sleep 60","timeout_s":120}
{"action":"exec","shell":"echo $$ > f.pid; exec sleep 47","timeout_s":60}
{"action":"done","summary":"never reached"}
MOCK
cat > "$TMP/mockcrash2.txt" <<'MOCK'
{"action":"task","op":"poll","id":1}
{"action":"done","summary":"asked after the crash"}
MOCK
(cd "$workcrash" && LIMES_MOCK="$TMP/mockcrash1.txt" LIMES_HOME="$workcrash/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session crash "start long work" > /dev/null 2>&1) &
crash_pid=$!
i=0
while [ $i -lt 200 ] && [ ! -f "$workcrash/t.pid" ]; do i=$((i + 1)); sleep 0.05; done
sleep 0.3
kill -9 "$crash_pid" 2>/dev/null || true
wait "$crash_pid" 2>/dev/null || true
kill -9 "$(cat "$workcrash/t.pid" 2>/dev/null || echo 0)" 2>/dev/null || true
kill -9 "$(cat "$workcrash/f.pid" 2>/dev/null || echo 0)" 2>/dev/null || true
(cd "$workcrash" && LIMES_MOCK="$TMP/mockcrash2.txt" LIMES_HOME="$workcrash/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session crash "ask again" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workcrash/.limes/sessions/crash/transcript.json")
case $notes in
  *'the session process stopped before this task finished'*)
    ok "a task cut off by a crash is reported as unfinished" ;;
  *'unknown task 1'*)
    bad "a crashed task was reported as never existing" ;;
  *) bad "a crashed task reported nothing useful: $(printf '%s' "$notes" | tail -2)" ;;
esac

# ---- cancelling a task the moment it is spawned ends it, not the table --------------
# The runner's abort handle is installed after the entry exists, so a cancel in that window
# has to stop the runner itself; otherwise a sub-agent keeps a whole model loop alive after
# being cancelled.
workc2=$TMP/workc2 && mkdir -p "$workc2"
cat > "$TMP/mockc2.txt" <<'MOCK'
@key=kid {"action":"exec","shell":"sleep 2; echo child-step","timeout_s":10}
@key=kid {"action":"done","summary":"child done"}
@key=parent {"action":"task","op":"spawn","kind":"agent","spec":"kid","workdir":null,"harness":"minimal"}
@key=parent {"action":"task","op":"cancel","id":1}
@key=parent {"action":"task","op":"wait","id":1,"timeout_s":3}
@key=parent {"action":"done","summary":"cancelled immediately"}
MOCK
(cd "$workc2" && LIMES_MOCK="$TMP/mockc2.txt" LIMES_HOME="$workc2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --allow-subagents --session c2 parent > /dev/null 2>&1)
check "cancelling a just-spawned sub-agent reports the cancel" "yes" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$workc2/.limes/sessions/c2/transcript.json" | grep -q 'task 1 cancelled' && echo yes || echo no)"
check "the cancelled sub-agent records that it was cancelled" "cancelled" \
  "$(jq -r '.status' "$workc2/.limes/sessions/c2/agents/agent-1/meta.json" 2>/dev/null || echo missing)"

# ---- a sub-agent cut off by a crash stops claiming to be running --------------------
# The child's own meta.json is what a person reads when asking what that agent was doing.
# A crashed parent used to leave it saying "running" for good.
worksc=$TMP/worksc && mkdir -p "$worksc"
cat > "$TMP/mocksc.txt" <<'MOCK'
@key=kid {"action":"exec","shell":"echo $$ > k.pid; exec sleep 51","timeout_s":120}
@key=kid {"action":"done","summary":"never"}
@key=parent3 {"action":"task","op":"spawn","kind":"agent","spec":"kid","workdir":null,"harness":"minimal"}
@key=parent3 {"action":"exec","shell":"echo $$ > f.pid; exec sleep 47","timeout_s":60}
@key=parent3 {"action":"done","summary":"never"}
MOCK
cat > "$TMP/mocksc2.txt" <<'MOCK'
@key=parent4 {"action":"done","summary":"asked after the crash"}
MOCK
(cd "$worksc" && LIMES_MOCK="$TMP/mocksc.txt" LIMES_HOME="$worksc/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --allow-subagents --session sc parent3 \
  > /dev/null 2>&1) &
sc_pid=$!
i=0
while [ $i -lt 200 ] && [ ! -f "$worksc/.limes/sessions/sc/agents/agent-1/meta.json" ]; do
  i=$((i + 1)); sleep 0.05
done
sleep 0.4
kill -9 "$sc_pid" 2>/dev/null || true
wait "$sc_pid" 2>/dev/null || true
kill -9 "$(cat "$worksc/k.pid" 2>/dev/null || echo 0)" 2>/dev/null || true
kill -9 "$(cat "$worksc/f.pid" 2>/dev/null || echo 0)" 2>/dev/null || true
(cd "$worksc" && LIMES_MOCK="$TMP/mocksc2.txt" LIMES_HOME="$worksc/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --allow-subagents --session sc parent4 \
  > /dev/null 2>&1)
check "a sub-agent cut off by a crash stops saying it is running" "failed" \
  "$(jq -r '.status' "$worksc/.limes/sessions/sc/agents/agent-1/meta.json" 2>/dev/null || echo missing)"

# the concurrent-job cap holds
workcap=$TMP/workcap && mkdir -p "$workcap"
i=1
: > "$TMP/mockcap.txt"
while [ $i -le 10 ]; do
  printf '{"action":"exec","shell":"sleep 60","background":true,"timeout_s":600}\n' >> "$TMP/mockcap.txt"
  i=$((i + 1))
done
printf '{"action":"done","summary":"cap tested"}\n' >> "$TMP/mockcap.txt"
(cd "$workcap" && LIMES_MOCK="$TMP/mockcap.txt" LIMES_HOME="$workcap/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session cap "too many jobs" > /dev/null 2>&1)
check "the ninth concurrent job is refused" "2" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$workcap/.limes/sessions/cap/transcript.json" | grep -c 'too many running tasks')"

# ---- a resumed session keeps its record: start time, total turns, total spend --------
workresume=$TMP/workresume && mkdir -p "$workresume"
cat > "$TMP/mockresume.txt" <<'MOCK'
{"action":"exec","shell":"printf one > a.txt","timeout_s":5}
{"action":"exec","shell":"printf two > b.txt","timeout_s":5}
{"action":"done","summary":"finished after resume"}
MOCK
(cd "$workresume" && LIMES_MOCK="$TMP/mockresume.txt" LIMES_MOCK_USAGE="1000,200,0" \
  LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_HOME="$workresume/.limes" LIMES_MAX_TURNS=1 \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session resumed "start" >/dev/null 2>&1 || true)
first_started=$(jq -r .started "$workresume/.limes/sessions/resumed/meta.json")
first_turns=$(jq -r .turns "$workresume/.limes/sessions/resumed/meta.json")
first_tokens=$(jq -r .in_tokens "$workresume/.limes/sessions/resumed/meta.json")
sleep 1
(cd "$workresume" && LIMES_MOCK="$TMP/mockresume.txt" LIMES_MOCK_USAGE="1000,200,0" \
  LIMES_PRICE_IN=0.15 LIMES_PRICE_OUT=0.60 LIMES_HOME="$workresume/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session resumed "continue" >/dev/null 2>&1)
second_started=$(jq -r .started "$workresume/.limes/sessions/resumed/meta.json")
second_turns=$(jq -r .turns "$workresume/.limes/sessions/resumed/meta.json")
second_tokens=$(jq -r .in_tokens "$workresume/.limes/sessions/resumed/meta.json")
check "a resumed session keeps its start time" "$first_started" "$second_started"
check "a resumed session adds to its turn count" "4" "$second_turns"
check "a resumed session adds to its token count" "4000" "$second_tokens"
check "a finished session records when it finished" "yes" \
  "$(jq -r 'if .finished then "yes" else "no" end' "$workresume/.limes/sessions/resumed/meta.json")"

# ---- an interrupt is recorded and stops what is running ----------------------------
# A foreground command's group must be stopped too: dropping the future kills only the
# child the host spawned, so a `make` tree would otherwise survive a Ctrl-C.
workint=$TMP/workint && mkdir -p "$workint"
cat > "$TMP/mockint.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'sleep 300 & echo $! > gc.pid; wait'","timeout_s":120}
{"action":"done","summary":"never"}
MOCK
(cd "$workint" && LIMES_MOCK="$TMP/mockint.txt" LIMES_HOME="$workint/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session int "interrupt me" > /dev/null 2>&1) &
interrupted=$!
sleep 2
kill -INT "$interrupted" 2>/dev/null || true
set +e
wait "$interrupted"
int_rc=$?
set -e
check "an interrupt exits with the SIGINT code" "130" "$int_rc"
check "an interrupt is recorded as interrupted" "interrupted" \
  "$(jq -r .status "$workint/.limes/sessions/int/meta.json")"
gc=$(cat "$workint/gc.pid" 2>/dev/null || echo "")
if [ -z "$gc" ]; then
  bad "the interrupted command never recorded its grandchild"
else
  state=$(grandchild_state "$workint")
  case $state in
    GONE|Z) ok "an interrupt stops the in-flight command's group (grandchild $state)" ;;
    *) bad "an interrupt left the in-flight command's grandchild running (state $state)"; pkill -9 -f 'sleep 300' 2>/dev/null || true ;;
  esac
fi

# ---- a command can be stopped the moment its output shows the failure ----------------
# A build that fails in the first seconds should end in the first seconds, not wait for its
# deadline: the host watches the output while the command runs.
workstop=$TMP/workstop && mkdir -p "$workstop"
cat > "$TMP/mockstop.txt" <<'MOCK'
{"action":"exec","shell":"for i in $(seq 1 100); do echo line $i; sleep 0.1; done","stop_on":"line 5","timeout_s":60}
{"action":"done","summary":"stopped early"}
MOCK
started=$(date +%s%N)
(cd "$workstop" && LIMES_MOCK="$TMP/mockstop.txt" LIMES_HOME="$workstop/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stop "stop early" > "$TMP/stop.out" 2> "$TMP/stop.err")
finished=$(date +%s%N)
stop_ms=$(( (finished - started) / 1000000 ))
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstop/.limes/sessions/stop/transcript.json")
case $notes in
  *'[stopped early: output matched "line 5"]'*) ok "the command was stopped by its output pattern" ;;
  *) bad "no early-stop marker in: $notes" ;;
esac
if [ "$stop_ms" -lt 3000 ]; then
  ok "the early stop took ${stop_ms} ms, not the command's 10 s"
else
  bad "the early stop took ${stop_ms} ms; the pattern did not stop it promptly"
fi

# a pattern that never appears must not change the outcome
worknomatch=$TMP/worknomatch && mkdir -p "$worknomatch"
cat > "$TMP/mocknomatch.txt" <<'MOCK'
{"action":"exec","shell":"echo all good; exit 0","stop_on":"never-appears","timeout_s":10}
{"action":"done","summary":"ran to completion"}
MOCK
(cd "$worknomatch" && LIMES_MOCK="$TMP/mocknomatch.txt" LIMES_HOME="$worknomatch/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session nomatch "no match" > /dev/null 2>&1)
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$worknomatch/.limes/sessions/nomatch/transcript.json")
case $notes in
  *'[stopped early'*) bad "an unmatched pattern still reported an early stop" ;;
  *'all good'*) ok "an unmatched pattern lets the command finish normally" ;;
  *) bad "the command's output is missing: $notes" ;;
esac

# the stop must take the process tree with it
workstoptree=$TMP/workstoptree && mkdir -p "$workstoptree"
cat > "$TMP/mockstoptree.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'sleep 30888 & echo ready; sleep 30999'","stop_on":"ready","timeout_s":60}
{"action":"done","summary":"tree stopped"}
MOCK
(cd "$workstoptree" && LIMES_MOCK="$TMP/mockstoptree.txt" LIMES_HOME="$workstoptree/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stoptree "stop a tree" > /dev/null 2>&1)
sleep 0.3
check "an early stop kills the command's process tree" "0" \
  "$(ps -eo cmd --no-headers | awk '($1=="sleep" && ($2=="30888" || $2=="30999"))' | wc -l | tr -d ' ')"

# ---- richer stops and streaming: stop_on list, hang_s, stream (WIT 0.3.0) ----------
# The model can ask for a list of stop patterns, a silence watchdog (`hang_s`), or a stream
# whose chunks the harness reads as they arrive. The end-to-end proof is what the guest puts
# in the transcript plus a generous upper bound where a missing stop would be obvious.

# a stop_on list: any pattern may match; the earliest one in the list wins
worklist=$TMP/worklist && mkdir -p "$worklist"
cat > "$TMP/mocklist.txt" <<'MOCK'
{"action":"exec","shell":"for i in 1 2 3 4 5; do echo line $i; sleep 0.2; done","stop_on":["NEVER","line 5"],"timeout_s":10}
{"action":"done","summary":"list stopped"}
MOCK
started=$(date +%s%N)
(cd "$worklist" && LIMES_MOCK="$TMP/mocklist.txt" LIMES_HOME="$worklist/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session list "stop on a list" > /dev/null 2>&1)
finished=$(date +%s%N)
list_ms=$(( (finished - started) / 1000000 ))
list_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$worklist/.limes/sessions/list/transcript.json")
case $list_notes in
  *'[stopped early: output matched "line 5"]'*) ok "a stop_on list stops the command on its first matching pattern" ;;
  *) bad "no stop_on list marker in: $list_notes" ;;
esac
case $list_notes in
  *'[exit 124]'*) ok "a stop_on list early stop exits 124" ;;
  *) bad "a stop_on list early stop did not report exit 124: $list_notes" ;;
esac
case $list_notes in
  *'line 6'*) bad "a stop_on list stop let output past the matched line: $list_notes" ;;
  *) ok "a stop_on list stop produced no output past the match" ;;
esac
if [ "$list_ms" -lt 5000 ]; then
  ok "the stop_on list stop was prompt (${list_ms} ms)"
else
  bad "the stop_on list stop took ${list_ms} ms"
fi

# hang_s: no output for the given seconds stops the command
workhang=$TMP/workhang && mkdir -p "$workhang"
cat > "$TMP/mockhang.txt" <<'MOCK'
{"action":"exec","shell":"echo first; sleep 10","hang_s":1,"timeout_s":20}
{"action":"done","summary":"hang stopped"}
MOCK
started=$(date +%s%N)
(cd "$workhang" && LIMES_MOCK="$TMP/mockhang.txt" LIMES_HOME="$workhang/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session hang "stop on silence" > /dev/null 2>&1)
finished=$(date +%s%N)
hang_ms=$(( (finished - started) / 1000000 ))
hang_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workhang/.limes/sessions/hang/transcript.json")
case $hang_notes in
  *'first'*) ok "output before a hang is kept" ;;
  *) bad "the command's output before the hang is missing: $hang_notes" ;;
esac
case $hang_notes in
  *'[stopped early: no output for 1s]'*) ok "hang_s stops a silent command" ;;
  *) bad "no hang marker in: $hang_notes" ;;
esac
case $hang_notes in
  *'[exit 124]'*) ok "a hang stop exits 124" ;;
  *) bad "a hang stop did not report exit 124: $hang_notes" ;;
esac
if [ "$hang_ms" -lt 8000 ]; then
  ok "the hang stop was prompt (${hang_ms} ms), not the command's 10 s"
else
  bad "the hang stop took ${hang_ms} ms; hang_s did not stop the command"
fi

# stream without stop_on: chunks are read as they arrive and the result is reported
workstream=$TMP/workstream && mkdir -p "$workstream"
cat > "$TMP/mockstream.txt" <<'MOCK'
{"action":"exec","shell":"echo s1; sleep 0.2; echo s2","stream":true,"timeout_s":10}
{"action":"done","summary":"stream done"}
MOCK
(cd "$workstream" && LIMES_MOCK="$TMP/mockstream.txt" LIMES_HOME="$workstream/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stream "stream a command" > /dev/null 2>&1)
stream_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstream/.limes/sessions/stream/transcript.json")
case $stream_notes in
  *'s1'*'s2'*) ok "a streamed command returns all its output" ;;
  *) bad "the stream lost output: $stream_notes" ;;
esac
case $stream_notes in
  *'[exit 0]'*) ok "a streamed command that finishes reports exit 0" ;;
  *) bad "a finished stream did not report exit 0: $stream_notes" ;;
esac
case $stream_notes in
  *'[stopped early'*) bad "a finished stream was marked stopped early: $stream_notes" ;;
  *) ok "a finished stream is not marked stopped early" ;;
esac

# stream with a stop_on list: the harness reads chunks and drops the stream on the match
workstreamstop=$TMP/workstreamstop && mkdir -p "$workstreamstop"
cat > "$TMP/mockstreamstop.txt" <<'MOCK'
{"action":"exec","shell":"for i in 1 2 3 4 5; do echo chunk-$i; sleep 0.3; done","stream":true,"stop_on":["chunk-2","chunk-4"],"timeout_s":10}
{"action":"done","summary":"stream stopped"}
MOCK
started=$(date +%s%N)
(cd "$workstreamstop" && LIMES_MOCK="$TMP/mockstreamstop.txt" LIMES_HOME="$workstreamstop/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session streamstop "stream and stop" > /dev/null 2>&1)
finished=$(date +%s%N)
streamstop_ms=$(( (finished - started) / 1000000 ))
streamstop_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstreamstop/.limes/sessions/streamstop/transcript.json")
case $streamstop_notes in
  *'chunk-1'*'chunk-2'*) ok "a streamed stop_on list stops on the earliest matching pattern" ;;
  *) bad "the streamed stop lost the chunks before the match: $streamstop_notes" ;;
esac
case $streamstop_notes in
  *'[stopped early: output matched "chunk-2"]'*) ok "a streamed stop_on list reports the matched pattern" ;;
  *) bad "no streamed stop_on marker in: $streamstop_notes" ;;
esac
case $streamstop_notes in
  *'[exit 124]'*) ok "a streamed stop_on list early stop exits 124" ;;
  *) bad "a streamed stop_on list early stop did not report exit 124: $streamstop_notes" ;;
esac
case $streamstop_notes in
  *'chunk-5'*) bad "a streamed stop_on list stop ran past the match: $streamstop_notes" ;;
  *) ok "a streamed stop_on list stop does not run past the match" ;;
esac
if [ "$streamstop_ms" -lt 5000 ]; then
  ok "the streamed stop_on list stop was prompt (${streamstop_ms} ms)"
else
  bad "the streamed stop_on list stop took ${streamstop_ms} ms"
fi

# stream with hang_s: the same watchdog, reported as a finished result
workstreamhang=$TMP/workstreamhang && mkdir -p "$workstreamhang"
cat > "$TMP/mockstreamhang.txt" <<'MOCK'
{"action":"exec","shell":"echo s1; sleep 10","stream":true,"hang_s":1,"timeout_s":20}
{"action":"done","summary":"stream hang stopped"}
MOCK
started=$(date +%s%N)
(cd "$workstreamhang" && LIMES_MOCK="$TMP/mockstreamhang.txt" LIMES_HOME="$workstreamhang/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session streamhang "stream and hang" > /dev/null 2>&1)
finished=$(date +%s%N)
streamhang_ms=$(( (finished - started) / 1000000 ))
streamhang_notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstreamhang/.limes/sessions/streamhang/transcript.json")
case $streamhang_notes in
  *'s1'*) ok "a streamed command with hang_s keeps its output before the hang" ;;
  *) bad "the streamed output before the hang is missing: $streamhang_notes" ;;
esac
case $streamhang_notes in
  *'[stopped early: no output for 1s]'*) ok "a streamed hang_s reports the hang marker" ;;
  *) bad "no streamed hang marker in: $streamhang_notes" ;;
esac
case $streamhang_notes in
  *'[exit 124]'*) ok "a streamed hang stop exits 124" ;;
  *) bad "a streamed hang stop did not report exit 124: $streamhang_notes" ;;
esac
if [ "$streamhang_ms" -lt 8000 ]; then
  ok "the streamed hang stop was prompt (${streamhang_ms} ms), not the command's 10 s"
else
  bad "the streamed hang stop took ${streamhang_ms} ms; hang_s did not stop the command"
fi

# ---- the host owns its whole descendant tree (subreaper + sweep) --------------------
# A command that calls `setsid` leaves its process group, so the deadline's group kill
# misses it. The host is a subreaper, so the orphan is reparented to it, and a sweep kills
# and reaps anything no command owns.
workesc=$TMP/workesc && mkdir -p "$workesc"
# These three run with LIMES_ISOLATE_COMMANDS=0: an isolated command dies with its own
# PID namespace, which is a stronger guarantee but exercises none of the subreaper sweep.
# The isolated path is covered by tests/isolation_tests.sh.
#
# The escapee timestamps itself, so "reclaimed" can be checked for *promptness*: a sweep
# that only ran at session end would let it tick for the whole session.
cat > "$TMP/mockesc.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'setsid bash -c \"while true; do date +%s.%N >> esc.ticks; sleep 0.05; done\" & echo $! > esc.pid; wait'","timeout_s":1}
{"action":"exec","shell":"sleep 2","timeout_s":10}
{"action":"done","summary":"escape tested"}
MOCK
(cd "$workesc" && LIMES_ISOLATE_COMMANDS=0 LIMES_MOCK="$TMP/mockesc.txt" LIMES_HOME="$workesc/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session escape "leave a setsid child" \
  > "$TMP/escape.out" 2> "$TMP/escape.err")
esc=$(cat "$workesc/esc.pid" 2>/dev/null || echo "")
if [ -z "$esc" ]; then
  bad "the escaping command never recorded its pid"
else
  if [ -d "/proc/$esc" ]; then
    bad "a setsid escapee survived the session (pid $esc)"
    kill -9 "$esc" 2>/dev/null || true
  else
    ok "a setsid escapee was reclaimed, not left behind"
  fi
fi
if [ -s "$workesc/esc.ticks" ]; then
  first=$(head -1 "$workesc/esc.ticks")
  last=$(tail -1 "$workesc/esc.ticks")
  span=$(awk -v f="$first" -v l="$last" 'BEGIN{printf "%.2f", l-f}')
  if awk -v s="$span" 'BEGIN{exit !(s < 2.8)}'; then
    ok "the escapee was reclaimed right after its deadline (${span}s of ticks)"
  else
    bad "the escapee kept running for ${span}s; the sweep is too late"
  fi
else
  bad "the escapee never ticked, so the promptness check cannot run"
fi
check "no stray of the escape is still running" "0" \
  "$(ps -eo cmd --no-headers | awk '$1=="sleep" && $2=="30333"' | wc -l | tr -d ' ')"
case $(cat "$TMP/escape.err") in
  *'reclaimed'*) ok "the host reports what it reclaimed, on stderr" ;;
  *) bad "the host said nothing about the stray it took: $(cat "$TMP/escape.err")" ;;
esac

# the sweep must not touch commands the session is actually running
worksafe=$TMP/worksafe && mkdir -p "$worksafe"
cat > "$TMP/mocksafe.txt" <<'MOCK'
{"action":"exec","shell":"sleep 2; echo job-done","background":true,"timeout_s":30}
{"action":"exec","shell":"true","timeout_s":5}
{"action":"exec","shell":"bash -c 'setsid sleep 30444 & echo $! > esc.pid; wait'","timeout_s":1}
{"action":"job","op":"wait","id":1,"timeout_s":30}
{"action":"done","summary":"job survived"}
MOCK
(cd "$worksafe" && LIMES_MOCK="$TMP/mocksafe.txt" LIMES_HOME="$worksafe/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session safe "sweep safely" \
  > "$TMP/safe.out" 2> "$TMP/safe.err")
check "a running background job is not swept" "yes" \
  "$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
     "$worksafe/.limes/sessions/safe/transcript.json" | grep -q 'task 1 exited with code 0' && echo yes || echo no)"

# killing a stray hands its children to the host, so the sweep must cascade
workcas=$TMP/workcas && mkdir -p "$workcas"
cat > "$TMP/mockcas.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'setsid bash -c \"sleep 30555; sleep 30666\" & echo $! > esc.pid; wait'","timeout_s":1}
{"action":"done","summary":"cascade tested"}
MOCK
(cd "$workcas" && LIMES_ISOLATE_COMMANDS=0 LIMES_MOCK="$TMP/mockcas.txt" LIMES_HOME="$workcas/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session cascade "cascade" \
  > /dev/null 2>&1)
check "the sweep cascades through the escapee's children" "0" \
  "$(ps -eo cmd --no-headers | awk '($1=="sleep" && ($2=="30555" || $2=="30666"))' | wc -l | tr -d ' ')"

# an interrupt takes them too
workint2=$TMP/workint2 && mkdir -p "$workint2"
cat > "$TMP/mockint2.txt" <<'MOCK'
{"action":"exec","shell":"bash -c 'setsid sleep 30777 & echo $! > esc.pid; wait'","timeout_s":120}
{"action":"done","summary":"never"}
MOCK
(cd "$workint2" && LIMES_ISOLATE_COMMANDS=0 LIMES_MOCK="$TMP/mockint2.txt" LIMES_HOME="$workint2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session int2 "interrupt an escape" \
  > /dev/null 2>&1) &
intpid=$!
sleep 2
kill -INT "$intpid" 2>/dev/null || true
set +e
wait "$intpid"
set -e
sleep 0.3
check "an interrupt reclaims setsid escapees too" "0" \
  "$(ps -eo cmd --no-headers | awk '$1=="sleep" && $2=="30777"' | wc -l | tr -d ' ')"

# the ownership model is visible
check "doctor reports the process ownership model" "yes" \
  "$("$LIMES_BIN" doctor 2>/dev/null | grep -qE 'processes: (subreaper|pid 1)' && echo yes || echo no)"

# ---- a person can talk to a running session ----------------------------------------
# The human's write surface is inbox.jsonl (append-only); the guest drains it at a turn
# boundary. The transcript is the model's surface, so the human never writes there. This
# session writes the *legacy* location (`<session>/inbox.jsonl`) on purpose: P0-2 moved the
# inbox to `<session>/human/inbox.jsonl`, and a session that predates the move must still be
# drained, so this is the compatibility check.
workhuman=$TMP/workhuman && mkdir -p "$workhuman"
cat > "$TMP/mockhuman.txt" <<'MOCK'
{"action":"exec","shell":"sleep 3","timeout_s":30}
{"action":"exec","shell":"sleep 1","timeout_s":30}
{"action":"done","summary":"finished after human input"}
MOCK
(cd "$workhuman" && LIMES_MOCK="$TMP/mockhuman.txt" LIMES_HOME="$workhuman/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session human "long task" \
  > "$TMP/human.out" 2> "$TMP/human.err") &
human_pid=$!
sleep 1.2
printf '请改用 make -j4\n' >> "$workhuman/.limes/sessions/human/inbox.jsonl"
wait "$human_pid" || true
check "the run finished after the human spoke" "finished after human input" "$(cat "$TMP/human.out")"
check "the human's message reached the model" "1" \
  "$(jq -r '[.[] | select(.content | startswith("[human]"))] | length' \
     "$workhuman/.limes/sessions/human/transcript.json" | tr -d ' ')"
check "the human's words were kept verbatim" "yes" \
  "$(jq -r '[.[] | select(.content | startswith("[human]")) | .content] | join("")' \
     "$workhuman/.limes/sessions/human/transcript.json" | grep -q 'make -j4' && echo yes || echo no)"
check "the inbox is not consumed by the run" "yes" \
  "$([ -f "$workhuman/.limes/sessions/human/inbox.jsonl" ] && echo yes || echo no)"

# ---- P0-2: the model's commands cannot speak as the human ---------------------------
# The inbox path used to be exported to every command as $LIMES_INBOX, so a command could
# append a line the host drained as "[human] ..." — the model forging a person. The variable
# is gone from the command environment (even when the deployment exports it for its own
# writer, which the decoy below checks); only the host and the writer know the path.
workforge=$TMP/workforge && mkdir -p "$workforge"
cat > "$TMP/mockforge.txt" <<'MOCK'
{"action":"exec","shell":"printenv LIMES_INBOX || echo LIMES_INBOX-unset","timeout_s":10}
{"action":"exec","shell":"echo '{\"pwned\":1}' >> \"$LIMES_INBOX\"","timeout_s":10}
{"action":"done","summary":"tried to forge a human"}
MOCK
(cd "$workforge" && LIMES_MOCK="$TMP/mockforge.txt" LIMES_HOME="$workforge/.limes" \
  LIMES_INBOX="$TMP/decoy-inbox.jsonl" LIMES_HUMAN_DIR="$TMP/decoy-human" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session forge "forge a human" \
  > "$TMP/forge.out" 2> "$TMP/forge.err") || true
forged=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workforge/.limes/sessions/forge/transcript.json")
case $forged in
  *'LIMES_INBOX-unset'*) ok "a command no longer sees \$LIMES_INBOX" ;;
  *) bad "a command still sees \$LIMES_INBOX: $forged" ;;
esac
case $forged in
  *'[exit 1]'*) ok "writing the inbox through \$LIMES_INBOX fails" ;;
  *) bad "the old forge command did not fail: $forged" ;;
esac
check "the model cannot forge a human message" "0" \
  "$(jq -r '[.[] | select(.content | startswith("[human]"))] | length' \
     "$workforge/.limes/sessions/forge/transcript.json" | tr -d ' ')"
check "the forge attempt created no inbox file" "no" \
  "$([ -e "$workforge/.limes/sessions/forge/inbox.jsonl" ] && echo yes || echo no)"
check "an exported inbox path is not inherited by commands" "no" \
  "$([ -e "$TMP/decoy-inbox.jsonl" ] && echo yes || echo no)"

# The host's own read side: a line appended at `<session>/human/inbox.jsonl` — the new
# location, which no command was told — still arrives as a `[human] ...` message.
workhuman2=$TMP/workhuman2 && mkdir -p "$workhuman2"
cat > "$TMP/mockhuman2.txt" <<'MOCK'
{"action":"exec","shell":"sleep 3","timeout_s":30}
{"action":"exec","shell":"sleep 1","timeout_s":30}
{"action":"done","summary":"finished after the isolated human spoke"}
MOCK
(cd "$workhuman2" && LIMES_MOCK="$TMP/mockhuman2.txt" LIMES_HOME="$workhuman2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session human2 "long task" \
  > "$TMP/human2.out" 2> "$TMP/human2.err") &
human2_pid=$!
sleep 1.2
mkdir -p "$workhuman2/.limes/sessions/human2/human"
printf 'the inbox moved and still works\n' >> "$workhuman2/.limes/sessions/human2/human/inbox.jsonl"
wait "$human2_pid" || true
check "the run finished after the isolated human spoke" "finished after the isolated human spoke" \
  "$(cat "$TMP/human2.out")"
check "the message in the isolated inbox reached the model" "1" \
  "$(jq -r '[.[] | select(.content | startswith("[human]"))] | length' \
     "$workhuman2/.limes/sessions/human2/transcript.json" | tr -d ' ')"

# ...and `LIMES_HUMAN_DIR` moves the whole surface out of the session directory, which is
# what a deployment mounts read-only for the agent (P0-3).
workdir2=$TMP/workdir2 && mkdir -p "$workdir2" "$TMP/humandir"
cat > "$TMP/mockdir2.txt" <<'MOCK'
{"action":"exec","shell":"sleep 3","timeout_s":30}
{"action":"exec","shell":"sleep 1","timeout_s":30}
{"action":"done","summary":"finished after the moved human spoke"}
MOCK
(cd "$workdir2" && LIMES_MOCK="$TMP/mockdir2.txt" LIMES_HOME="$workdir2/.limes" \
  LIMES_HUMAN_DIR="$TMP/humandir" LIMES_AGENT_COMPONENT="$AGENT" \
  "$LIMES_BIN" run --session moved "long task" > "$TMP/dir2.out" 2> "$TMP/dir2.err") &
dir2_pid=$!
sleep 1.2
printf 'through LIMES_HUMAN_DIR\n' >> "$TMP/humandir/inbox.jsonl"
wait "$dir2_pid" || true
check "LIMES_HUMAN_DIR is where the host reads the human from" "1" \
  "$(jq -r '[.[] | select(.content | startswith("[human]"))] | length' \
     "$workdir2/.limes/sessions/moved/transcript.json" | tr -d ' ')"

# ---- `limes say`: a request key makes a retried send a no-op -----------------------
# The idempotency key lives in `requests.jsonl` beside the resolved human inbox. A key
# already recorded means the call appends nothing and exits 0; a new key appends the message
# first, then the key; blank or oversized keys are refused before anything is written.
worksay=$TMP/worksay && mkdir -p "$worksay"
sayhome=$worksay/.limes
sayinbox=$sayhome/sessions/h1/human/inbox.jsonl
saykeys=$sayhome/sessions/h1/human/requests.jsonl
(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "first" > "$TMP/say1.out" 2> "$TMP/say1.err")
check "a plain limes say appends one inbox line" "1" "$(wc -l < "$sayinbox" | tr -d ' ')"
check "a plain limes say reports where it went" "yes" \
  "$(grep -q "^sent to h1 (.*inbox.jsonl)$" "$TMP/say1.out" && echo yes || echo no)"

(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "keyed one" --request-id k1 > "$TMP/say2.out" 2> "$TMP/say2.err")
check "a keyed limes say appends its message" "2" "$(wc -l < "$sayinbox" | tr -d ' ')"
set +e
(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "keyed one" --request-id k1 > "$TMP/say3.out" 2> "$TMP/say3.err")
say_dup_rc=$?
set -e
check "a repeated request key exits 0" "0" "$say_dup_rc"
check "a repeated request key says nothing was appended" \
  "already recorded for h1 (request_id k1); nothing appended" "$(cat "$TMP/say3.out")"
check "a repeated request key leaves the inbox unchanged" "2" "$(wc -l < "$sayinbox" | tr -d ' ')"

(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say --request-id=k2 h1 "keyed two" > "$TMP/say4.out" 2> "$TMP/say4.err")
check "a new key with --request-id=KEY before the id appends" "3" \
  "$(wc -l < "$sayinbox" | tr -d ' ')"
check "the second key gets its own sidecar line" "2" "$(wc -l < "$saykeys" | tr -d ' ')"
check "the sidecar holds both keys in order" "k1 k2" \
  "$(jq -r .request_id "$saykeys" | tr '\n' ' ' | sed 's/ $//')"

longkey=$(printf '%129s' '' | tr ' ' 'k')
set +e
(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "bad blank" --request-id "   " > "$TMP/say5.out" 2> "$TMP/say5.err")
say_blank_rc=$?
(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "bad long" --request-id "$longkey" > "$TMP/say6.out" 2> "$TMP/say6.err")
say_long_rc=$?
(cd "$worksay" && LIMES_HOME="$sayhome" "$LIMES_BIN" say h1 "bad empty" --request-id= > "$TMP/say7.out" 2> "$TMP/say7.err")
say_empty_rc=$?
set -e
check "a blank request key is refused" "nonzero" \
  "$([ "$say_blank_rc" -ne 0 ] && echo nonzero || echo zero)"
check "a blank request key names the rule" "yes" \
  "$(grep -q 'request_id must not be blank' "$TMP/say5.err" && echo yes || echo no)"
check "an oversized request key is refused" "nonzero" \
  "$([ "$say_long_rc" -ne 0 ] && echo nonzero || echo zero)"
check "an oversized request key names the limit" "yes" \
  "$(grep -q 'request_id must be at most 128 bytes' "$TMP/say6.err" && echo yes || echo no)"
check "an empty --request-id= value is refused" "nonzero" \
  "$([ "$say_empty_rc" -ne 0 ] && echo nonzero || echo no)"
check "refused keys append nothing to the inbox" "3" "$(wc -l < "$sayinbox" | tr -d ' ')"
check "refused keys append nothing to the sidecar" "2" "$(wc -l < "$saykeys" | tr -d ' ')"

# ---- a person can stop the command that is running ---------------------------------
# Touching <session>/stop kills the running command's group and returns exit 130 as a
# normal tool result: the run continues, the model sees what happened.
workstop2=$TMP/workstop2 && mkdir -p "$workstop2"
cat > "$TMP/mockstop2.txt" <<'MOCK'
{"action":"exec","shell":"sleep 30","timeout_s":60}
{"action":"done","summary":"continued after stop"}
MOCK
(cd "$workstop2" && LIMES_MOCK="$TMP/mockstop2.txt" LIMES_HOME="$workstop2/.limes" \
  LIMES_AGENT_COMPONENT="$AGENT" "$LIMES_BIN" run --session stop2 "long command" \
  > "$TMP/stop2.out" 2> "$TMP/stop2.err") &
stop_pid=$!
# Wait until the host has published its pid file before asking it to stop: under load a
# fixed sleep can fire while the run is still starting, and `limes stop` then fails before
# the command (and this test) ever reaches the stop path.
i=0
while [ ! -f "$workstop2/.limes/sessions/stop2/host.pid" ] && [ "$i" -lt 100 ]; do
  sleep 0.1
  i=$((i + 1))
done
sleep 1
(cd "$workstop2" && LIMES_HOME="$workstop2/.limes" "$LIMES_BIN" stop stop2 > /dev/null 2>&1)
wait "$stop_pid" || true
check "a stopped command does not end the run" "continued after stop" "$(cat "$TMP/stop2.out")"
notes=$(jq -r '[.[] | select(.role == "user") | .content] | join("\n")' \
  "$workstop2/.limes/sessions/stop2/transcript.json")
case $notes in
  *'[stopped by the human]'*) ok "the model is told the command was stopped by a person" ;;
  *) bad "no human-stop marker in the transcript: $notes" ;;
esac
case $notes in
  *'[exit 130]'*) ok "the stopped command reports exit 130" ;;
  *) bad "the stopped command did not report exit 130" ;;
esac
check "the stopped command left no process behind" "0" \
  "$(ps -eo cmd --no-headers | awk '$1=="sleep" && $2=="30"' | wc -l | tr -d ' ')"

# ---- the pure kernel is still reachable in-process ---------------------------------
smoke=$(LIMES_KERNEL="$KERNEL" "$LIMES_BIN" kernel version 2>&1)
case $smoke in
  *'limes-kernel'*) ok "the embedded host still runs the kernel fixture" ;;
  *) bad "the embedded host cannot run the kernel fixture: $smoke" ;;
esac

# ---- a cancelled sub-agent always leaves a readable record --------------------------
# In its own file because it loops: the race has two halves (a cancel landing before the
# runner's first step, and a cancel of a task still queued behind another sub-agent).
if ! LIMES_BIN="$LIMES_BIN" LIMES_AGENT_COMPONENT="$AGENT" sh "$ROOT/tests/cancel_race_tests.sh"; then
  fails=$((fails + 1))
fi

printf '\n%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then echo "all host checks passed"; else echo "$fails host check(s) failed"; exit 1; fi
